import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../core/lru_cache.dart';
import '../core/voxel_worker_sizing.dart';
import '../meshing/terrain_chunk_mesher.dart';
import '../meshing/terrain_quad_record.dart';
import 'chunk_streamer.dart';
import 'chunk_worker_config.dart';

final class _Worker {
  _Worker(this.isolate, this.port);
  final Isolate isolate;
  final SendPort port;
  int pending = 0;

  // Main-isolate view of the column revisions cached on this physical worker.
  final LruCache<int, int> cachedRevisions = LruCache(maxEntries: ChunkWorkerPool.maxCachedColumnsPerWorker);
}

/// Native `Isolate.spawn` worker pool implementing [RevisionAwareChunkJobs] with:
/// - least-loaded scheduling for stateless [generate] jobs
/// - **strict spatial shard pinning** (`shardForChunk(cx, cz)`) for [mesh] jobs
/// - **per-worker LRU column revision caching**, eliding transfer of unchanged
///   32 KB neighbour column volumes across remeshes and adjacent chunks.
///
/// Uses raw `dart:isolate` rather than Squadron so arbitrary user-supplied
/// [ChunkGenerator] closures can be sent directly across isolate startup
/// handshakes without fixed Web Worker entrypoints (contrast `VoxelWorkerPool`,
/// which targets cross-platform Native + Web Worker board meshing/visibility).
final class ChunkWorkerPool implements RevisionAwareChunkJobs {
  /// Creates a worker pool with [config] and [workers] isolates (defaulting to
  /// [defaultWorkers]).
  ///
  /// Throws an [ArgumentError] if [workers] is less than `1`.
  ChunkWorkerPool(this.config, {int? workers}) : workers = workers ?? defaultWorkers {
    if (this.workers < 1) {
      throw ArgumentError.value(this.workers, 'workers', 'Expected at least 1 worker');
    }
  }

  /// Recommended worker count derived from [Platform.numberOfProcessors].
  static int get defaultWorkers => workersFor(Platform.numberOfProcessors);

  /// Computes the recommended worker count for a machine with [cores] CPUs.
  static int workersFor(int cores) => VoxelWorkerSizing.workersForCores(cores);

  /// Max cached `32 KB` columns held per worker isolate (`8 MB` per worker).
  static const int maxCachedColumnsPerWorker = 256;

  /// Startup configuration passed to each spawned worker isolate.
  final ChunkWorkerConfig config;

  /// Number of worker isolates managed by this pool.
  final int workers;

  final List<_Worker> _workers = [];
  final Map<int, _Worker> _byIndex = {};
  final ReceivePort _inbox = ReceivePort();
  final ReceivePort _exits = ReceivePort();
  final Map<int, Completer<Object?>> _waiting = {};
  final Map<int, _Worker> _owner = {};

  int _nextId = 1;
  bool _disposed = false;
  int _columnCacheHits = 0;
  int _columnCacheMisses = 0;

  /// Number of neighbour column transfers skipped via per-worker revision hits.
  int get columnCacheHits => _columnCacheHits;

  /// Number of neighbour column transfers sent due to cache misses or updates.
  int get columnCacheMisses => _columnCacheMisses;

  /// Deterministic spatial shard index in `0 ..< workers` for chunk `(cx, cz)`.
  int shardForChunk(int cx, int cz) => VoxelWorkerSizing.spatialShard2D(cx, cz, _workers.length);

  /// Spawns all worker isolates and waits for each to report ready.
  Future<void> start() async {
    _inbox.listen(_onReply);
    _exits.listen(_onExit);
    for (var i = 0; i < workers; i++) {
      final ready = ReceivePort();
      final isolate = await Isolate.spawn(
        _workerMain,
        [ready.sendPort, _inbox.sendPort, config],
        paused: true,
        debugName: 'voxel-stream-worker-$i',
      );
      isolate.addErrorListener(ready.sendPort);
      isolate.addOnExitListener(ready.sendPort, response: 'exit');
      isolate.resume(isolate.pauseCapability!);
      final first = await ready.first;
      ready.close();
      if (first is! SendPort) {
        isolate.kill(priority: Isolate.immediate);
        if (first is List<Object?>) throw RemoteError(first[0] as String, first[1] as String);
        throw StateError('voxel-stream-worker-$i exited while starting');
      }
      final worker = _Worker(isolate, first);
      _byIndex[i] = worker;
      isolate.addOnExitListener(_exits.sendPort, response: i);
      _workers.add(worker);
    }
  }

  void _onReply(Object? message) {
    final list = message as List<Object?>;
    final id = list[0] as int;
    final c = _waiting.remove(id);
    _owner.remove(id)?.pending--;
    if (c == null) return;
    if (list.length == 4) {
      c.completeError(RemoteError(list[2] as String, list[3] as String));
    } else {
      c.complete(list[1]);
    }
  }

  void _onExit(Object? message) {
    final worker = _byIndex.remove(message as int);
    if (worker == null) return;
    _workers.remove(worker);
    for (final id in [
      for (final e in _owner.entries)
        if (e.value == worker) e.key,
    ]) {
      _owner.remove(id);
      _waiting.remove(id)?.completeError(StateError('voxel-stream-worker exited while running job $id'));
    }
  }

  _Worker _leastLoaded() {
    var best = _workers.first;
    for (var i = 1; i < _workers.length; i++) {
      if (_workers[i].pending < best.pending) best = _workers[i];
    }
    return best;
  }

  Future<Object?> _sendTo(_Worker w, List<Object?> payload) {
    if (_disposed) return Future.error(const ChunkJobCancelled('worker pool disposed'));
    if (_workers.isEmpty) return Future.error(StateError('no chunk worker alive'));
    final id = _nextId++;
    final c = Completer<Object?>();
    _waiting[id] = c;
    w.pending++;
    _owner[id] = w;
    w.port.send([id, ...payload]);
    return c.future;
  }

  @override
  Future<Uint8List> generate(int cx, int cz, [int dimension = 0]) async {
    if (_workers.isEmpty) throw StateError('no chunk worker alive');
    final bytes = await _sendTo(_leastLoaded(), ['gen', cx, cz, dimension]) as TransferableTypedData;
    return bytes.materialize().asUint8List();
  }

  @override
  Future<TerrainChunkMesh> mesh(int cx, int cz, List<Uint8List?> ring, {List<int>? ringRevisions}) =>
      meshWithRevisions(cx, cz, ring, ringRevisions ?? const []);

  @override
  Future<TerrainChunkMesh> meshWithRevisions(int cx, int cz, List<Uint8List?> ring, List<int> ringRevisions) async {
    if (_workers.isEmpty) throw StateError('no chunk worker alive');
    final w = _workers[shardForChunk(cx, cz)];
    final ringPayload = List<Object?>.filled(9, null);
    for (var i = 0; i < 9; i++) {
      final vol = ring[i];
      if (vol == null) continue;
      final ncx = cx + ChunkStreamer.ring[i].x;
      final ncz = cz + ChunkStreamer.ring[i].z;
      final key = ChunkStreamer.keyOf(ncx, ncz);
      final rev = ringRevisions.length == 9 ? ringRevisions[i] : 0;
      if (rev > 0 && w.cachedRevisions.get(key) == rev) {
        _columnCacheHits++;
        ringPayload[i] = [key, rev, null];
      } else {
        if (rev > 0) {
          w.cachedRevisions.put(key, rev);
        }
        _columnCacheMisses++;
        ringPayload[i] = [
          key,
          rev,
          TransferableTypedData.fromList([vol]),
        ];
      }
    }

    final reply = (await _sendTo(w, ['mesh', cx, cz, ringPayload])) as List<Object?>;
    Uint32List quads(int i) {
      final td = reply[i] as TransferableTypedData;
      final bytes = td.materialize();
      return bytes.asUint32List();
    }

    Uint8List bytes(int i) => (reply[i] as TransferableTypedData).materialize().asUint8List();
    Uint16List u16(int i) => (reply[i] as TransferableTypedData).materialize().asUint16List();

    return TerrainChunkMesh(
      quads(0),
      quads(1),
      quads(2),
      quads(3),
      sky: bytes(4),
      block: bytes(5),
      sectionVisibility: u16(6),
      minY: reply[7] as double,
      maxY: reply[8] as double,
      aoVerts: reply[9] as int,
      ms: reply[10] as double,
    );
  }

  /// Number of generation and meshing jobs currently awaiting worker replies.
  int get inflight => _waiting.length;

  /// Terminates all worker isolates, closes ports, and cancels in-flight jobs.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _exits.close();
    for (final w in _workers) {
      w.isolate.kill(priority: Isolate.immediate);
    }
    _workers.clear();
    _byIndex.clear();
    _inbox.close();
    for (final c in _waiting.values) {
      if (!c.isCompleted) c.completeError(const ChunkJobCancelled('worker pool disposed'));
    }
    _waiting.clear();
    _owner.clear();
  }
}

void _workerMain(List<Object?> args) {
  final ready = args[0] as SendPort;
  final out = args[1] as SendPort;
  final config = args[2] as ChunkWorkerConfig;
  final generator = config.generator();
  final mesher = config.table.mesher(lighting: config.lighting);
  final columnCache = LruCache<int, ({int rev, Uint8List bytes})>(
    maxEntries: ChunkWorkerPool.maxCachedColumnsPerWorker,
  );
  final port = ReceivePort();
  ready.send(port.sendPort);
  port.listen((message) {
    final list = message as List<Object?>;
    final id = list[0] as int;
    try {
      out.send([id, _run(generator, mesher, columnCache, list)]);
    } catch (e, st) {
      out.send([id, null, e.toString(), st.toString()]);
    }
  });
}

Object? _run(
  ChunkGenerator generator,
  ChunkMesher mesher,
  LruCache<int, ({int rev, Uint8List bytes})> columnCache,
  List<Object?> list,
) {
  final kind = list[1] as String;
  if (kind == 'gen') {
    final blocks = generator.generateIn(list[2] as int, list[3] as int, list[4] as int);
    return TransferableTypedData.fromList([blocks]);
  }
  if (kind != 'mesh') throw ArgumentError.value(kind, 'kind', 'unknown chunk job');

  final ringPayload = list[4] as List<Object?>;
  final ring = List<Uint8List?>.filled(9, null);
  for (var i = 0; i < 9; i++) {
    final entry = ringPayload[i] as List<Object?>?;
    if (entry == null) continue;
    final key = entry[0] as int;
    final rev = entry[1] as int;
    final td = entry[2] as TransferableTypedData?;
    if (td != null) {
      final vol = td.materialize().asUint8List();
      if (rev > 0) {
        columnCache.put(key, (rev: rev, bytes: vol));
      }
      ring[i] = vol;
    } else {
      final cached = columnCache.get(key);
      if (cached == null || cached.rev != rev) {
        throw StateError('Worker column cache miss for key=$key rev=$rev');
      }
      ring[i] = cached.bytes;
    }
  }

  final r = mesher.buildPacked(list[2] as int, list[3] as int, ring);
  return [
    TransferableTypedData.fromList([r.solidQuads]),
    TransferableTypedData.fromList([r.liquidQuads]),
    TransferableTypedData.fromList([r.cutoutQuads]),
    TransferableTypedData.fromList([r.glowQuads]),
    TransferableTypedData.fromList([r.sky]),
    TransferableTypedData.fromList([r.block]),
    TransferableTypedData.fromList([r.sectionVisibility]),
    r.minY,
    r.maxY,
    r.aoVerts,
    r.ms,
  ];
}
