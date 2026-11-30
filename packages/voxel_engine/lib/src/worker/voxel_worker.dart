import 'dart:async';
import 'dart:typed_data';

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../meshing/voxel_mesh_types.dart';
import 'voxel_task.dart';
import 'voxel_worker_pool.dart';
import 'voxel_worker_protocol.dart';

/// One scene's snapshots and results; physical threads belong to Squadron.
class VoxelWorker {
  /// Creates a worker session backed by [_pool] with identifier [_id] and
  /// concurrency limit [maxPending].
  VoxelWorker.session(this._pool, this._id, {required this.maxPending});
  final VoxelWorkerPool _pool;
  final int _id;

  /// Maximum number of meshing jobs allowed in flight for this session.
  final int maxPending;

  /// Unique session identifier assigned by the owning [VoxelWorkerPool].
  int get sessionId => _id;
  bool _ownsPool = false, _disposed = false;

  /// Maximum number of chunk snapshots retained in this session's LRU cache.
  static const maxCachedChunks = VoxelWorkerCommand.maxCachedChunks;
  final _sources = <ChunkKey, ({VoxelChunk source, int revision, Uint8List bytes})>{};
  final _pending = <Completer<List<VoxelMeshPart>>, ({VoxelTask<VoxelWorkerResult>? task, Future<void> settled})>{};
  final _stats = <int, Map<String, Object>>{};
  Future<void> _released = Future.value();

  /// Standalone tools/tests own their pool. App screens use pool.acquire().
  static Future<VoxelWorker> start({int workerCount = 1}) async {
    final pool = VoxelWorkerPool(workerCount: workerCount);
    await pool.start();
    return pool.acquire().._ownsPool = true;
  }

  /// Future that completes once this session has drained and cleared worker state.
  Future<void> get released => _released;

  /// Aggregated per-thread meshing and transfer metrics combined with pool stats.
  Map<String, Object> get measurementStats {
    final result = <String, Object>{};
    for (final stats in _stats.values) {
      for (final entry in stats.entries) {
        final old = result[entry.key], value = entry.value;
        result[entry.key] = !entry.key.startsWith('workerLast') && old is num && value is num ? old + value : value;
      }
    }
    return {...result, ..._pool.measurementStats};
  }

  /// Meshes [job] on a pool worker using cached chunk snapshots and returns the
  /// resulting mesh parts.
  Future<List<VoxelMeshPart>> mesh(VoxelMeshJob job) {
    if (_disposed) return Future.error(StateError('Voxel worker is closed.'));
    if (_pending.length >= maxPending) {
      return Future.error(StateError('Voxel worker is busy.'));
    }
    if (job.chunks.length > maxCachedChunks) {
      return Future.error(ArgumentError('Mesh neighborhood exceeds capacity.'));
    }
    final chunks = <ChunkKey, Uint8List>{};
    for (final entry in job.chunks.entries) {
      final source = entry.value as VoxelChunk;
      var snapshot = _sources.remove(entry.key);
      if (snapshot == null || !identical(snapshot.source, source) || snapshot.revision != source.revision) {
        snapshot = (source: source, revision: source.revision, bytes: source.snapshotBytes());
      }
      _sources[entry.key] = snapshot;
      chunks[entry.key] = snapshot.bytes;
    }
    while (_sources.length > maxCachedChunks) {
      _sources.remove(_sources.keys.first);
    }
    final input = VoxelWorkerInput(
      VoxelMeshJob(
        region: job.region,
        chunks: const {},
        width: job.width,
        height: job.height,
        depth: job.depth,
        step: job.step,
        renderColors: job.renderColors.isEmpty ? const {} : Map.of(job.renderColors),
        rounded: job.rounded,
      ),
      chunks,
    );
    final pending = Completer<List<VoxelMeshPart>>();
    VoxelTask<VoxelWorkerResult>? task;
    Future<void> taskSettled = Future<void>.value();
    late final Future<VoxelWorkerResult> valueFuture;
    try {
      final scheduled = _pool.scheduleMeshTracked(_id, input);
      task = scheduled.task;
      taskSettled = scheduled.settled;
      valueFuture = task.value;
    } catch (error, stack) {
      valueFuture = Future.error(error, stack);
    }
    final running = valueFuture
        .then<void>(
          (result) {
            if (_disposed) return;
            _pending.remove(pending);
            _stats[result.thread] = result.stats;
            pending.complete(result.parts);
          },
          onError: (Object error, StackTrace stack) {
            if (!_disposed) {
              _pending.remove(pending);
              pending.completeError(error, stack);
            }
          },
        )
        .whenComplete(() {
          _pending.remove(pending);
        });
    _pending[pending] = (task: task, settled: Future.wait([running, taskSettled]).then<void>((_) {}));
    return pending.future;
  }

  /// Cancels pending jobs, releases worker-side session state, and disposes the
  /// underlying pool if owned by this worker.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _sources.clear();
    final entries = _pending.entries.toList();
    for (final entry in entries) {
      entry.value.task?.cancel('Voxel worker was disposed.');
      entry.key.completeError(StateError('Voxel worker was disposed.'));
    }
    final drained = Future.wait([for (final entry in entries) entry.value.settled]).then<void>((_) {});
    _released = _pool.releaseSession(_id, drained);
    unawaited(_released.then<void>((_) {}, onError: (Object _, StackTrace _) {}));
    if (_ownsPool) _pool.dispose();
  }
}
