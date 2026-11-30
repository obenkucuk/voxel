import 'dart:async';
import 'dart:typed_data';

import '../core/lru_cache.dart';
import '../core/voxel_worker_sizing.dart';
import '../meshing/terrain_chunk_mesher.dart';
import '../meshing/terrain_quad_record.dart';
import 'chunk_streamer.dart';
import 'chunk_worker_config.dart';

/// Web-safe fallback [ChunkWorkerPool] implementing [RevisionAwareChunkJobs]
/// without `dart:io` or `dart:isolate`.
///
/// Mirrors the native `Isolate.spawn` pool API used for arbitrary user
/// [ChunkGenerator] closures (contrast `VoxelWorkerPool`, which uses Squadron
/// for cross-platform Native + Web Worker board meshing and visibility).
final class ChunkWorkerPool implements RevisionAwareChunkJobs {
  /// Creates a web fallback worker pool with [config] and logical [workers]
  /// count (defaulting to [defaultWorkers]).
  ///
  /// Throws an [ArgumentError] if [workers] is less than `1`.
  ChunkWorkerPool(this.config, {int? workers}) : workers = workers ?? defaultWorkers {
    if (this.workers < 1) {
      throw ArgumentError.value(this.workers, 'workers', 'Expected at least 1 worker');
    }
  }

  /// Default logical worker count on web platforms (`1`).
  static int get defaultWorkers => 1;

  /// Computes the recommended worker count for a machine with [cores] CPUs.
  static int workersFor(int cores) => VoxelWorkerSizing.workersForCores(cores);

  /// Maximum number of cached column revisions tracked by the pool.
  static const int maxCachedColumnsPerWorker = 256;

  /// Startup configuration used to create the generator and mesher.
  final ChunkWorkerConfig config;

  /// Configured logical worker count.
  final int workers;

  ChunkGenerator? _generator;
  ChunkMesher? _mesher;
  final LruCache<int, int> _cachedRevisions = LruCache(maxEntries: maxCachedColumnsPerWorker);

  bool _started = false;
  bool _disposed = false;
  int _inflight = 0;
  int _columnCacheHits = 0;
  int _columnCacheMisses = 0;

  /// Number of neighbour column revision lookups that hit the LRU cache.
  int get columnCacheHits => _columnCacheHits;

  /// Number of neighbour column revision lookups that missed the LRU cache.
  int get columnCacheMisses => _columnCacheMisses;

  /// Number of asynchronous chunk jobs currently queued or executing.
  int get inflight => _inflight;

  /// Deterministic spatial shard index in `0 ..< workers` for chunk `([cx], [cz])`.
  int shardForChunk(int cx, int cz) => VoxelWorkerSizing.spatialShard2D(cx, cz, workers);

  /// Initializes the local generator and mesher instances.
  Future<void> start() async {
    if (_disposed) throw const ChunkJobCancelled('worker pool disposed');
    _generator = config.generator();
    _mesher = config.table.mesher(lighting: config.lighting);
    _started = true;
  }

  @override
  Future<Uint8List> generate(int cx, int cz, [int dimension = 0]) {
    if (_disposed) return Future.error(const ChunkJobCancelled('worker pool disposed'));
    if (!_started) return Future.error(StateError('no chunk worker alive'));
    _inflight++;
    return Future<Uint8List>(() {
      try {
        if (_disposed) throw const ChunkJobCancelled('worker pool disposed');
        return _generator!.generateIn(cx, cz, dimension);
      } finally {
        _inflight--;
      }
    });
  }

  @override
  Future<TerrainChunkMesh> mesh(int cx, int cz, List<Uint8List?> ring, {List<int>? ringRevisions}) =>
      meshWithRevisions(cx, cz, ring, ringRevisions ?? const []);

  @override
  Future<TerrainChunkMesh> meshWithRevisions(int cx, int cz, List<Uint8List?> ring, List<int> ringRevisions) {
    if (_disposed) return Future.error(const ChunkJobCancelled('worker pool disposed'));
    if (!_started) return Future.error(StateError('no chunk worker alive'));
    for (var i = 0; i < 9; i++) {
      final vol = ring[i];
      if (vol == null) continue;
      final ncx = cx + ChunkStreamer.ring[i].x;
      final ncz = cz + ChunkStreamer.ring[i].z;
      final key = ChunkStreamer.keyOf(ncx, ncz);
      final rev = ringRevisions.length == 9 ? ringRevisions[i] : 0;
      if (rev > 0 && _cachedRevisions.get(key) == rev) {
        _columnCacheHits++;
      } else {
        if (rev > 0) _cachedRevisions.put(key, rev);
        _columnCacheMisses++;
      }
    }
    _inflight++;
    return Future<TerrainChunkMesh>(() {
      try {
        if (_disposed) throw const ChunkJobCancelled('worker pool disposed');
        return _mesher!.buildPacked(cx, cz, ring);
      } finally {
        _inflight--;
      }
    });
  }

  /// Marks the pool as disposed and clears cached column revisions.
  void dispose() {
    _disposed = true;
    _started = false;
    _cachedRevisions.clear();
  }
}
