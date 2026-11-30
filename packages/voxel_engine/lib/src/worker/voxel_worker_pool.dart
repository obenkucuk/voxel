import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:squadron/squadron.dart';

import '../codec/voxel_compiled_codec.dart';
import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_mask_grid.dart';
import '../core/voxel_model.dart';
import '../core/voxel_preparation_profile.dart';
import '../core/voxel_worker_sizing.dart';
import '../meshing/voxel_mesh_types.dart';
import 'voxel_task.dart';
import 'voxel_worker.dart';
import 'voxel_worker_buffers.dart';
import 'voxel_worker_entry.dart';
import 'voxel_worker_protocol.dart';

/// Result of a background shooting-visibility scan along with the exact
/// [VoxelModel.revision] and [VoxelModel.chunkCount] encoded when the worker
/// started the scan.
typedef VisibilityScanResult = ({Uint32List rayHits, Uint32List uniqueHits, int modelRevision, int chunkCount});

/// Standalone loaders can own a short-lived pool; app loaders pass the ready
/// service from Splash. No Flutter compute/native branching at call sites.
Future<VoxelModel> decodeVoxelAsset(Uint8List bytes, {String? sourceSha256, VoxelWorkerPool? pool}) async {
  if (pool != null) return pool.decode(bytes, sourceSha256: sourceSha256);
  final owned = VoxelWorkerPool(workerCount: 1);
  try {
    await owned.start();
    return await owned.decode(bytes, sourceSha256: sourceSha256);
  } finally {
    owned.dispose();
  }
}

/// Decodes a compiled `.vxc.gzip` asset (both voxel model and optional embedded
/// level metadata) in a single background worker pass.
Future<DecodedCompiledVoxel> decodeCompiledVoxelAsset(
  Uint8List bytes, {
  String? sourceSha256,
  VoxelWorkerPool? pool,
}) async {
  if (pool != null) return pool.decodeCompiled(bytes, sourceSha256: sourceSha256);
  final owned = VoxelWorkerPool(workerCount: 1);
  try {
    await owned.start();
    return await owned.decodeCompiled(bytes, sourceSha256: sourceSha256);
  } finally {
    owned.dispose();
  }
}

/// Application-owned, bounded Squadron pool for cross-platform Native + Web
/// Worker board meshing, asset decoding, and visibility scans. Scene sessions
/// never own threads. Each shard is a 1-worker Squadron `WorkerPool`
/// (`maxParallel: 1`), enabling deterministic region affinity for
/// `_RegionMeshCache` hits while keeping full Squadron lifecycle,
/// load-balancing overflow, and pending task cancellation.
///
/// Uses Squadron (fixed entrypoint) rather than `ChunkWorkerPool`'s raw
/// `Isolate.spawn`, which handles arbitrary user-supplied `ChunkGenerator`
/// closures on native platforms.
class VoxelWorkerPool {
  /// Default board-game profile (`1..2` workers): Shard 0 keeps visibility scans
  /// hot while Shard 1 prioritizes live edit remeshing.
  factory VoxelWorkerPool({int workerCount = 2}) => VoxelWorkerPool.board(workerCount: workerCount);

  /// Board profile (`1..2` workers): preserves idle Shard 1 preference for
  /// live remeshing and overflow balancing.
  VoxelWorkerPool.board({this.workerCount = 2}) : _strictPinning = false {
    if (workerCount < 1 || workerCount > 2) {
      throw ArgumentError.value(workerCount, 'workerCount', 'Expected 1 or 2');
    }
    _initShards();
  }

  /// Open-world streaming profile (`meshWorkers >= 1`): strictly pins each
  /// spatial region hash to a single shard with zero cross-worker hopping so
  /// per-worker chunk delta caches never thrash.
  VoxelWorkerPool.streaming({int meshWorkers = 4}) : workerCount = meshWorkers, _strictPinning = true {
    if (meshWorkers < 1) {
      throw ArgumentError.value(meshWorkers, 'meshWorkers', 'Expected at least 1 worker');
    }
    _initShards();
  }

  void _initShards() {
    _shards = [
      for (var i = 0; i < workerCount; i++)
        _Pool((exceptions) {
          final worker = _Worker(_threads.length, exceptions);
          _threads.add(worker);
          return worker;
        }),
    ];
  }

  /// Number of single-worker Squadron shards managed by this pool.
  final int workerCount;
  final bool _strictPinning;
  late final List<_Pool> _shards;

  /// Whether regions are strictly pinned to a single shard (`streaming` mode).
  bool get isStrictPinning => _strictPinning;
  final _threads = <_Worker>[];
  final _sessions = <int, VoxelWorker>{};
  final _releasing = <Future<void>>{};
  Future<void>? _starting;
  bool _ready = false, _disposed = false;
  int _nextSession = 0;

  /// Whether all worker shards are warmed up and the pool has not been disposed.
  bool get isReady => _ready && !_disposed;

  int get _poolSize => _shards.fold(0, (n, s) => n + s.size);
  int get _poolPendingWorkload => _shards.fold(0, (n, s) => n + s.pendingWorkload);

  /// Starts and warms up all worker shards before exposing the pool for use.
  Future<void> start() {
    if (_disposed) return Future.error(StateError('Voxel pool is closed.'));
    return _starting ??= _start();
  }

  Future<void> _start() async {
    try {
      await Future.wait([for (final shard in _shards) shard.start()]);
      if (_disposed || _poolSize != workerCount || _threads.any((worker) => !worker.isConnected)) {
        throw StateError('Voxel workers did not all become ready.');
      }
      // Exercise each shard, protocol and both mesher paths in Splash.
      // Delete the synthetic session before exposing the pool to any scene.
      final model = VoxelModel(width: 2, height: 2, depth: 2)..setBlock(0, 0, 0, 0xffffffff);
      final key = (x: 0, y: 0, z: 0);
      final chunks = {key: (model.chunkReader(key) as VoxelChunk).snapshotBytes()};
      await Future.wait([
        for (final shard in _shards)
          shard.execute((worker) async {
            for (final rounded in [false, true]) {
              await worker.mesh(
                -1,
                VoxelWorkerInput(
                  VoxelMeshJob(region: key, chunks: const {}, width: 2, height: 2, depth: 2, rounded: rounded),
                  chunks,
                ),
              );
            }
            await worker.clearSession(-1);
          }),
      ]);
      if (_disposed) throw StateError('Voxel pool closed during warmup.');
      _ready = true;
    } catch (_) {
      dispose();
      // Shutdown may have preceded completion of the async thread startup.
      // Terminate late arrivals as well, even if dispose has already run.
      for (final shard in _shards) {
        shard.terminate();
      }
      for (final worker in _threads) {
        worker.terminate();
      }
      rethrow;
    }
  }

  /// Synchronous after Splash: no spawn, handshake, or worker reservation.
  VoxelWorker acquire() {
    _checkReady();
    final id = _nextSession++;
    final session = VoxelWorker.session(this, id, maxPending: workerCount);
    _sessions[id] = session;
    return session;
  }

  void _checkReady() {
    if (!_ready || _disposed) throw StateError('Voxel pool is not ready.');
  }

  /// Deterministic spatial shard index for [region] in `0 ..< workerCount`.
  int shardIndexForRegion(ChunkKey region) =>
      VoxelWorkerSizing.spatialShard3D(region.x, region.y, region.z, _shards.length);

  _Pool _selectMeshShard(ChunkKey region) {
    if (_shards.length == 1) return _shards[0];
    final preferredIndex = shardIndexForRegion(region);
    final preferred = _shards[preferredIndex];
    if (_strictPinning) {
      return preferred;
    }
    // Prefer shard 1 for live remeshing when idle so shard 0 keeps its
    // visibility-scan delta mirror hot without contention.
    final secondary = _shards[1];
    if (secondary.activeLoad == 0) {
      return secondary;
    }
    if (preferred.activeLoad == 0) {
      return preferred;
    }
    for (final shard in _shards) {
      if (!identical(shard, preferred) && shard.activeLoad == 0) {
        return shard;
      }
    }
    return preferred;
  }

  _Pool _selectScanShard() => _shards[0];

  _Pool _selectLeastLoadedShard() {
    if (_shards.length == 1) return _shards[0];
    var best = _shards[0];
    var bestLoad = best.activeLoad;
    for (var i = 1; i < _shards.length; i++) {
      final shard = _shards[i];
      final load = shard.activeLoad;
      if (load < bestLoad) {
        best = shard;
        bestLoad = load;
      }
    }
    return best;
  }

  /// Schedules a meshing [input] for [session] and returns both the cancellable
  /// [VoxelTask] and a `settled` future that completes after worker execution.
  ({VoxelTask<VoxelWorkerResult> task, Future<void> settled}) scheduleMeshTracked(int session, VoxelWorkerInput input) {
    _checkReady();
    return _selectMeshShard(input.job.region).scheduleTracked((worker) {
      if (!_sessions.containsKey(session)) {
        throw StateError('Voxel session was released.');
      }
      // Snapshot selection, delta transfer and meshing all use the worker
      // reserved by this callback (maxParallel is one).
      return worker.mesh(session, input);
    });
  }

  /// Schedules a cancellable meshing [input] for [session] on its target shard.
  VoxelTask<VoxelWorkerResult> scheduleMesh(int session, VoxelWorkerInput input) =>
      scheduleMeshTracked(session, input).task;

  /// Meshes [input] for [session] on a background worker and awaits the result.
  Future<VoxelWorkerResult> mesh(int session, VoxelWorkerInput input) => scheduleMesh(session, input).value;

  /// Decodes raw voxel asset [bytes] into a [VoxelModel] on the least-loaded shard.
  Future<VoxelModel> decode(Uint8List bytes, {String? sourceSha256}) {
    _checkReady();
    final payload = packBytes(bytes);
    return _selectLeastLoadedShard().executeTracked(
      (worker) async => unpackModel(
        await worker.send(
          VoxelWorkerCommand.decode,
          args: [payload, sourceSha256],
          inspectRequest: true,
          inspectResponse: true,
        ) as Object,
      ),
    );
  }

  /// Decodes a compiled `.vxc.gzip` asset [bytes] and its optional metadata on
  /// the least-loaded shard.
  Future<DecodedCompiledVoxel> decodeCompiled(Uint8List bytes, {String? sourceSha256}) {
    _checkReady();
    final payload = packBytes(bytes);
    return _selectLeastLoadedShard().executeTracked((worker) async {
      final response = await worker.send(
        VoxelWorkerCommand.decodeCompiled,
        args: [payload, sourceSha256],
        inspectRequest: true,
        inspectResponse: true,
      ) as List;
      final model = unpackModel(response[0] as Object);
      final digest = response[1] as String;
      final rawMeta = response[2];
      final metadata = rawMeta == null ? null : unpackBytes(rawMeta as Object);
      return (model: model, sourceSha256: digest, metadata: metadata);
    });
  }

  /// Schedules a full shooting-visibility raycast grid on a background worker
  /// using per-worker delta chunk caching and zero-copy typed-list unpacking.
  /// Callers can cancel the returned [VoxelTask] if a newer scan supersedes it.
  VoxelTask<VisibilityScanResult> scheduleScanVisibility({
    required VoxelGridReader model,
    VoxelGridReader? overlay,
    required int resolution,
    required double ox,
    required double oy,
    required double oz,
    required double dx,
    required double dy,
    required double dz,
    required double sx,
    required double sy,
    required double sz,
    required double ux,
    required double uy,
    required double uz,
  }) {
    _checkReady();
    return _selectScanShard()
        .scheduleTracked(
          (worker) => worker.scanVisibility(
            model: model,
            overlay: overlay,
            resolution: resolution,
            ox: ox,
            oy: oy,
            oz: oz,
            dx: dx,
            dy: dy,
            dz: dz,
            sx: sx,
            sy: sy,
            sz: sz,
            ux: ux,
            uy: uy,
            uz: uz,
          ),
        )
        .task;
  }

  /// Offloads a full shooting-visibility raycast grid to a background Squadron worker
  /// using per-worker delta chunk caching and zero-copy typed-list unpacking.
  Future<VisibilityScanResult> scanVisibility({
    required VoxelGridReader model,
    VoxelGridReader? overlay,
    required int resolution,
    required double ox,
    required double oy,
    required double oz,
    required double dx,
    required double dy,
    required double dz,
    required double sx,
    required double sy,
    required double sz,
    required double ux,
    required double uy,
    required double uz,
  }) => scheduleScanVisibility(
    model: model,
    overlay: overlay,
    resolution: resolution,
    ox: ox,
    oy: oy,
    oz: oz,
    dx: dx,
    dy: dy,
    dz: dz,
    sx: sx,
    sy: sy,
    sz: sz,
    ux: ux,
    uy: uy,
    uz: uz,
  ).value;

  /// Releases session [id] once its [drained] work finishes and clears its
  /// cached state from every worker thread.
  Future<void> releaseSession(int id, Future<void> drained) {
    _sessions.remove(id);
    late final Future<void> release;
    release = (() async {
      // Client cancellation is immediate; CPU work drains before state deletion.
      await drained;
      if (_disposed) return;
      await Future.wait([for (final worker in _threads) worker.clearSession(id)]);
    })().whenComplete(() => _releasing.remove(release));
    _releasing.add(release);
    return release;
  }

  /// Waits until all in-progress session release operations have completed.
  Future<void> drainReleasedSessions() async {
    while (_releasing.isNotEmpty) {
      await Future.wait(_releasing.toList());
    }
  }

  /// Current pool readiness, worker, session, and queue telemetry counters.
  Map<String, Object> get measurementStats => {
    'poolReady': _ready && !_disposed,
    'poolWorkerCount': _disposed ? 0 : _poolSize,
    'poolWorkersStarted': _threads.length,
    'poolActiveSessions': _sessions.length,
    'poolReleasingSessions': _releasing.length,
    'poolQueuedJobs': _poolPendingWorkload,
  };

  /// Queries each worker thread for its internal cache and session status counts.
  Future<List<Map<String, int>>> inspectWorkers() async {
    _checkReady();
    return Future.wait([
      for (final worker in _threads) worker.send(VoxelWorkerCommand.status).then(Squadron.converter.map<String, int>()),
    ]);
  }

  /// Disposes all active sessions, cancels queued tasks, and terminates workers.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _ready = false;
    for (final session in _sessions.values.toList()) {
      session.dispose();
    }
    for (final shard in _shards) {
      shard.cancelAll('Voxel pool was disposed.');
      shard.terminate();
    }
    for (final worker in _threads) {
      worker.forgetSources();
    }
  }
}

class _Pool extends WorkerPool<_Worker> {
  _Pool(super.factory)
    : super(concurrencySettings: const ConcurrencySettings(minWorkers: 1, maxWorkers: 1, maxParallel: 1));

  int _active = 0;
  int get activeLoad => _active;

  ({VoxelTask<T> task, Future<void> settled}) scheduleTracked<T>(Future<T> Function(_Worker worker) fn) {
    _active++;
    var started = false;
    var activeDecremented = false;
    final settled = Completer<void>();
    void finish() {
      if (!activeDecremented) {
        activeDecremented = true;
        _active--;
      }
      if (!settled.isCompleted) {
        settled.complete();
      }
    }

    final ValueTask<T> rawTask;
    try {
      rawTask = scheduleValueTask((worker) async {
        started = true;
        try {
          return await fn(worker);
        } finally {
          finish();
        }
      });
    } catch (_) {
      finish();
      rethrow;
    }
    final task = VoxelTask<T>(
      rawTask.value.then<T>(
        (value) => value,
        onError: (Object error, StackTrace stack) {
          if (error is SquadronCanceledException) {
            Error.throwWithStackTrace(VoxelTaskCanceledException(error.message), stack);
          }
          if (error is TaskCanceledException) {
            Error.throwWithStackTrace(VoxelTaskCanceledException(error.message), stack);
          }
          if (error is TaskTerminatedException) {
            Error.throwWithStackTrace(VoxelTaskCanceledException(error.message), stack);
          }
          Error.throwWithStackTrace(error, stack);
        },
      ),
      rawTask.cancel,
      () => rawTask.isCanceled,
    );
    unawaited(
      task.value.then<void>(
        (_) => finish(),
        onError: (Object _, StackTrace _) {
          // Squadron's ValueTask.cancel() rejects task.value immediately even
          // when fn(worker) is already running on the isolate. Keep _active
          // and settled alive until fn's finally block finishes; only finish
          // here when cancellation prevented fn from ever starting.
          if (!started) finish();
        },
      ),
    );
    return (task: task, settled: settled.future);
  }

  Future<T> executeTracked<T>(Future<T> Function(_Worker worker) fn) => scheduleTracked(fn).task.value;
}

final class _ScanModelMirror {
  int _width = -1, _height = -1, _depth = -1;
  final _chunks = <ChunkKey, ({VoxelChunk source, int revision})>{};
  VoxelModel? _lastModel;
  int _lastRevision = -1;
  VoxelMaskGrid? _lastMask;

  void reset() {
    _width = -1;
    _height = -1;
    _depth = -1;
    _chunks.clear();
    _lastModel = null;
    _lastRevision = -1;
    _lastMask = null;
  }

  List<Object>? encode(VoxelGridReader? grid) {
    if (grid == null) {
      reset();
      return null;
    }
    if (grid is VoxelMaskGrid) {
      _width = -1;
      _height = -1;
      _depth = -1;
      _chunks.clear();
      _lastModel = null;
      _lastRevision = -1;
      if (identical(_lastMask, grid)) {
        return const [0];
      }
      _lastMask = grid;
      final chunks = <List<Object>>[];
      for (final chunk in grid.chunks) {
        final bits = chunk.bits;
        final bytes = Uint8List.view(bits.buffer, bits.offsetInBytes, bits.lengthInBytes);
        chunks.add([chunk.cx, chunk.cy, chunk.cz, packBytes(bytes), chunk.subMask[0], chunk.subMask[1]]);
      }
      return [1, grid.width, grid.height, grid.depth, chunks];
    }
    if (grid is VoxelModel) {
      _lastMask = null;
      final fullReset = _width != grid.width || _height != grid.height || _depth != grid.depth;
      if (!fullReset && identical(_lastModel, grid) && _lastRevision == grid.revision) {
        return const [0];
      }
      if (fullReset) {
        _width = grid.width;
        _height = grid.height;
        _depth = grid.depth;
        _chunks.clear();
      }
      _lastModel = grid;
      _lastRevision = grid.revision;
      final removed = <List<int>>[];
      if (!fullReset && _chunks.isNotEmpty) {
        for (final key in _chunks.keys) {
          if (grid.chunkReader(key) == null) {
            removed.add(encodeChunkKey(key));
          }
        }
        if (removed.isNotEmpty) {
          for (final key in removed) {
            _chunks.remove(decodeChunkKey(key));
          }
        }
      }
      final updates = <List<Object?>>[];
      for (final key in grid.chunkKeys) {
        final chunk = grid.chunkReader(key) as VoxelChunk;
        final prev = _chunks[key];
        if (chunk.count == 0) {
          if (prev != null) {
            removed.add(encodeChunkKey(key));
            _chunks.remove(key);
          }
          continue;
        }
        if (prev == null || !identical(prev.source, chunk) || prev.revision != chunk.revision) {
          if (chunk.isFullySolid) {
            updates.add([key.x, key.y, key.z, null, 0, 0]);
          } else {
            final occ = chunk.occupancy!;
            final bytes = Uint8List.view(occ.cells.buffer, occ.cells.offsetInBytes, occ.cells.lengthInBytes);
            updates.add([key.x, key.y, key.z, packBytes(bytes), occ.coarse4[0], occ.coarse4[1]]);
          }
          _chunks[key] = (source: chunk, revision: chunk.revision);
        }
      }
      return [2, fullReset, grid.width, grid.height, grid.depth, removed, updates];
    }
    throw UnsupportedError('Unsupported visibility scan grid type: ${grid.runtimeType}');
  }
}

class _Worker extends Worker {
  _Worker(this.id, ExceptionManager exceptions) : super(voxelWorkerEntry, exceptionManager: exceptions);
  final int id;
  final _sources = <int, LinkedHashMap<ChunkKey, Uint8List>>{};
  final _transfers = <int, ({int bytes, int copied, int hits})>{};
  final _submitMicros = <int, int>{}, _replyMicros = <int, int>{};
  final _scanModelMirror = _ScanModelMirror();
  final _scanOverlayMirror = _ScanModelMirror();

  @override
  List<Object?>? getStartArgs() => null;

  Future<VisibilityScanResult> scanVisibility({
    required VoxelGridReader model,
    VoxelGridReader? overlay,
    required int resolution,
    required double ox,
    required double oy,
    required double oz,
    required double dx,
    required double dy,
    required double dz,
    required double sx,
    required double sy,
    required double sz,
    required double ux,
    required double uy,
    required double uz,
  }) async {
    final int modelRevision;
    final int chunkCount;
    if (model is VoxelModel) {
      modelRevision = model.revision;
      chunkCount = model.chunkCount;
    } else if (model is VoxelMaskGrid) {
      modelRevision = 0;
      chunkCount = model.chunks.length;
    } else {
      throw UnsupportedError('Unsupported visibility scan model type: ${model.runtimeType}');
    }
    final modelPayload = _scanModelMirror.encode(model)!;
    final overlayPayload = _scanOverlayMirror.encode(overlay);
    try {
      final reply = await send(
        VoxelWorkerCommand.visibilityScan,
        args: [modelPayload, overlayPayload, resolution, ox, oy, oz, dx, dy, dz, sx, sy, sz, ux, uy, uz],
        inspectRequest: true,
        inspectResponse: true,
      ) as List;
      final rayBytes = unpackBytes(reply[0] as Object);
      final uniqueBytes = unpackBytes(reply[1] as Object);
      Uint32List asUint32(Uint8List bytes) {
        final aligned = (bytes.offsetInBytes & 3) == 0 ? bytes : Uint8List.fromList(bytes);
        return aligned.buffer.asUint32List(aligned.offsetInBytes, aligned.lengthInBytes >> 2);
      }

      return (
        rayHits: asUint32(rayBytes),
        uniqueHits: asUint32(uniqueBytes),
        modelRevision: modelRevision,
        chunkCount: chunkCount,
      );
    } catch (_) {
      _scanModelMirror.reset();
      _scanOverlayMirror.reset();
      rethrow;
    }
  }

  Future<VoxelWorkerResult> mesh(int session, VoxelWorkerInput input) async {
    final submitStart = preparationNowMicros();
    final sources = _sources.putIfAbsent(session, LinkedHashMap.new);
    final updates = <List<Object>>[], evictions = <List<int>>[];
    final previous = _transfers[session] ?? (bytes: 0, copied: 0, hits: 0);
    var bytes = previous.bytes, copied = previous.copied, hits = previous.hits;
    for (final entry in input.chunks.entries) {
      if (!identical(sources.remove(entry.key), entry.value)) {
        updates.add([encodeChunkKey(entry.key), packBytes(entry.value)]);
        bytes += entry.value.length;
        copied++;
      } else {
        hits++;
      }
      sources[entry.key] = entry.value;
    }
    while (sources.length > VoxelWorkerCommand.maxCachedChunks) {
      final key = sources.keys.first;
      sources.remove(key);
      evictions.add(encodeChunkKey(key));
    }
    _transfers[session] = (bytes: bytes, copied: copied, hits: hits);
    final job = input.job;
    try {
      final response = send(
        VoxelWorkerCommand.mesh,
        args: [
          session,
          encodeChunkKey(job.region),
          job.width,
          job.height,
          job.depth,
          job.step,
          job.renderColors,
          job.rounded,
          [for (final key in input.chunks.keys) encodeChunkKey(key)],
          updates,
          evictions,
        ],
        inspectRequest: true,
        inspectResponse: true,
      );
      final submitMicros = (_submitMicros[session] ?? 0) + preparationNowMicros() - submitStart;
      _submitMicros[session] = submitMicros;
      final reply = await response as List;
      final replyStart = preparationNowMicros();
      final kinds = Squadron.converter.list<int>()(reply[1]);
      final records = reply[0] as List;
      final parts = [
        for (var i = 0; i < records.length; i++)
          VoxelMeshPart(
            Float32List.sublistView(unpackBytes(records[i] as Object)),
            kind: VoxelMeshKind.values[kinds[i]],
          ),
      ];
      final replyMicros = (_replyMicros[session] ?? 0) + preparationNowMicros() - replyStart;
      if (_sources.containsKey(session)) {
        _replyMicros[session] = replyMicros;
      }
      return VoxelWorkerResult(parts, id, {
        ...Map<String, Object>.from(reply[2] as Map),
        'workerInputBytesTransferred': bytes,
        'workerChunksCopied': copied,
        'workerInputCacheHits': hits,
        'workerTotalSubmitCpuMs': submitMicros / 1000,
        'workerTotalReplyCpuMs': replyMicros / 1000,
      });
    } catch (_) {
      try {
        await clearSession(session);
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> clearSession(int id) async {
    final existed = _sources.remove(id) != null;
    _transfers.remove(id);
    _submitMicros.remove(id);
    _replyMicros.remove(id);
    if (existed && !isStopped) {
      await send(VoxelWorkerCommand.clear, args: [id]);
    }
  }

  void forgetSources() {
    _sources.clear();
    _transfers.clear();
    _submitMicros.clear();
    _replyMicros.clear();
    _scanModelMirror.reset();
    _scanOverlayMirror.reset();
  }
}
