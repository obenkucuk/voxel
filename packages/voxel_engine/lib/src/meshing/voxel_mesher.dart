import 'dart:collection';
import 'dart:typed_data';

import 'package:collection/collection.dart';

import '../core/lru_cache.dart';
import '../core/voxel_bit_ops.dart';
import '../core/voxel_model.dart';
import 'voxel_mesh_types.dart';
export 'voxel_mesh_types.dart';

part 'voxel_greedy_mesher.dart';
part 'voxel_mesher_scratch.dart';
part 'voxel_mesher_writer.dart';
part 'voxel_rounded_mesher.dart';

final _statelessScratch = _CompositeScratch();

/// O(region volume + output faces), O(region volume + output) space.
/// Each directional mask is reused. Greedy rectangles merge only equal colors.
List<VoxelMeshPart> meshVoxelRegion(VoxelMeshJob job) => _meshRegionWithScratch(job, _statelessScratch);

List<VoxelMeshPart> _meshRegionWithScratch(VoxelMeshJob job, _CompositeScratch scratch) {
  if (job.rounded && job.step > 16) {
    job = VoxelMeshJob(
      region: job.region,
      chunks: job.chunks,
      width: job.width,
      height: job.height,
      depth: job.depth,
      step: 16,
      renderColors: job.renderColors,
      rounded: job.rounded,
    );
  }
  if (job.rounded) {
    return _meshRoundedRegion(job, scratch);
  }
  return _meshDirectSharpFaces(job, scratch);
}

/// Worker-owned, bounded reuse for frequently edited regions at supported detail levels.
/// Actual source/halo values are compared, so skipped jobs, replacements and
/// unknown edits cannot leave stale geometry. Output buffers never alias cache.
final class VoxelMesher {
  /// Creates a stateful voxel mesher with an LRU cache bounded by
  /// [maxCachedBytes] and [maxCachedRegions].
  VoxelMesher({this.maxCachedBytes = 8 * 1024 * 1024, this.maxCachedRegions = 8})
    : _cache = LruCache<int, _RegionMeshCache>(
        maxEntries: maxCachedRegions,
        maxBytes: maxCachedBytes,
        sizeOf: (entry) => entry.bytes,
      );

  /// Maximum estimated memory in bytes retained by the incremental region cache.
  final int maxCachedBytes;

  /// Maximum number of regions retained in the incremental region cache.
  final int maxCachedRegions;
  final _scratch = _CompositeScratch();
  final LruCache<int, _RegionMeshCache> _cache;
  final LinkedHashSet<int> _recent = LinkedHashSet();
  int _full = 0, _incremental = 0, _slices = 0;

  /// Diagnostic counters describing cache occupancy and build statistics.
  Map<String, int> get measurementStats => {
    'mesherCachedRegions': _cache.length,
    'mesherCacheBytesEstimate': _cache.bytes,
    'mesherFullBuilds': _full,
    'mesherIncrementalUpdates': _incremental,
    'mesherRebuiltRoundedSlices': _slices,
  };

  /// Meshes [job], incrementally rebuilding only dirty slices when a compatible
  /// cached region snapshot is available.
  List<VoxelMeshPart> mesh(VoxelMeshJob job) {
    final regionKey = PackedChunkKey.fromKey(job.region).raw;
    var entry = _cache.take(regionKey);
    final supported = job.step == 1 && job.rounded;
    if (!supported || maxCachedRegions <= 0 || maxCachedBytes <= 0) {
      _recent.remove(regionKey);
      _full++;
      return _meshRegionWithScratch(job, _scratch);
    }
    final seen = _recent.remove(regionKey);
    _recent.add(regionKey);
    while (_recent.length > 64) {
      _recent.remove(_recent.first);
    }
    if (!seen && entry == null) {
      _full++;
      return _meshRegionWithScratch(job, _scratch);
    }
    if (entry == null || !entry.matches(job)) entry = _RegionMeshCache(job);
    _scratch.loadBlocksOnly(job);
    final changed = entry.findChangedBlocks(_scratch._blocks);
    if (changed != null) {
      entry.markDirtySlices(changed);
    } else {
      entry.invalidate();
    }
    entry.source.setAll(0, _scratch._blocks);
    final parts = _meshRoundedRegion(job, _scratch, cache: entry, blocksLoaded: true);
    if (entry.lastIncremental) {
      _incremental++;
    } else {
      _full++;
    }
    _slices += entry.rebuiltSlices;
    entry.valid = true;
    _cache.put(regionKey, entry);
    return parts;
  }

  /// Evicts all cached region snapshots and recent-access history.
  void clear() {
    _cache.clear();
    _recent.clear();
  }
}

final class _RegionMeshCache {
  _RegionMeshCache(VoxelMeshJob job)
    : width = job.width,
      height = job.height,
      depth = job.depth,
      rounded = job.rounded,
      step = job.step,
      colors = Map.of(job.renderColors),
      roundedSlices = List<List<VoxelMeshPart>>.generate(voxelRegionSize, (_) => const []),
      dirtyRoundedSlices = Uint8List(voxelRegionSize);

  final int width, height, depth, step;
  final bool rounded;
  final Map<int, int> colors;
  final source = Uint32List(_CompositeScratch.b * _CompositeScratch.b * _CompositeScratch.b);
  final List<List<VoxelMeshPart>> roundedSlices;
  final Uint8List dirtyRoundedSlices;
  bool valid = false, lastIncremental = false;
  int rebuiltSlices = 0;

  bool matches(VoxelMeshJob job) =>
      step == job.step &&
      width == job.width &&
      height == job.height &&
      depth == job.depth &&
      rounded == job.rounded &&
      const MapEquality<int, int>().equals(colors, job.renderColors);

  int get bytes {
    var total = source.lengthInBytes + dirtyRoundedSlices.lengthInBytes + voxelRegionSize * 8 + 256;
    for (final slice in roundedSlices) {
      for (final part in slice) {
        total += part.gpuBytes + 64;
      }
    }
    return total;
  }

  void resetIncrementalCounters() {
    rebuiltSlices = 0;
    dirtyRoundedSlices.fillRange(0, dirtyRoundedSlices.length, 0);
    lastIncremental = false;
  }

  void invalidate() {
    resetIncrementalCounters();
    valid = false;
  }

  /// Returns changed block indices when within [VoxelChange.maxTrackedCells],
  /// or `null` when a full rebuild is required.
  List<int>? findChangedBlocks(Uint32List blocks) {
    resetIncrementalCounters();
    if (!valid) return null;
    final changed = <int>[];
    for (var i = 0; i < source.length; i++) {
      if (source[i] == blocks[i]) continue;
      changed.add(i);
      if (changed.length > VoxelChange.maxTrackedCells) return null;
    }
    return changed;
  }

  void markDirtySlices(List<int> changed) {
    lastIncremental = true;
    const b = _CompositeScratch.b;
    for (final index in changed) {
      final y = index ~/ (b * b) - 1;
      if (y >= 0 && y < voxelRegionSize) {
        dirtyRoundedSlices[y] = 1;
      }
    }
  }
}
