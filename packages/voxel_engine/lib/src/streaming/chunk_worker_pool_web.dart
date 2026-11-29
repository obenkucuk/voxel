import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import '../core/lru_cache.dart';
import '../meshing/terrain_chunk_mesher.dart';
import '../meshing/terrain_quad_record.dart';
import 'chunk_streamer.dart';
import 'chunk_worker_config.dart';

/// Web-safe fallback [ChunkWorkerPool] implementing [RevisionAwareChunkJobs]
/// without `dart:io` or `dart:isolate`.
final class ChunkWorkerPool implements RevisionAwareChunkJobs {
  ChunkWorkerPool(this.config, {int? workers}) : workers = workers ?? defaultWorkers {
    if (this.workers < 1) {
      throw ArgumentError.value(this.workers, 'workers', 'Expected at least 1 worker');
    }
  }

  static int get defaultWorkers => 1;

  static int workersFor(int cores) => math.max(1, cores * 2 ~/ 3);

  static const int maxCachedColumnsPerWorker = 256;

  final ChunkWorkerConfig config;
  final int workers;

  ChunkGenerator? _generator;
  ChunkMesher? _mesher;
  final LruCache<int, int> _cachedRevisions = LruCache(maxEntries: maxCachedColumnsPerWorker);

  bool _started = false;
  bool _disposed = false;
  int _inflight = 0;
  int _columnCacheHits = 0;
  int _columnCacheMisses = 0;

  int get columnCacheHits => _columnCacheHits;
  int get columnCacheMisses => _columnCacheMisses;
  int get inflight => _inflight;

  int shardForChunk(int cx, int cz) => (((cx * 73856093) ^ (cz * 83492791)) & 0x7fffffff) % workers;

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

  void dispose() {
    _disposed = true;
    _started = false;
    _cachedRevisions.clear();
  }
}
