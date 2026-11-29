import 'dart:collection';
import 'dart:typed_data';

import 'package:collection/collection.dart';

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
  VoxelMesher({this.maxCachedBytes = 8 * 1024 * 1024, this.maxCachedRegions = 8});
  final int maxCachedBytes, maxCachedRegions;
  final _scratch = _CompositeScratch();
  final LinkedHashMap<int, _RegionMeshCache> _cache = LinkedHashMap();
  final LinkedHashSet<int> _recent = LinkedHashSet();
  int _bytes = 0, _full = 0, _incremental = 0, _slices = 0;

  Map<String, int> get measurementStats => {
    'mesherCachedRegions': _cache.length,
    'mesherCacheBytesEstimate': _bytes,
    'mesherFullBuilds': _full,
    'mesherIncrementalUpdates': _incremental,
    'mesherRebuiltRoundedSlices': _slices,
  };

  List<VoxelMeshPart> mesh(VoxelMeshJob job) {
    final regionKey = PackedChunkKey.fromKey(job.region).raw;
    var entry = _cache.remove(regionKey);
    if (entry != null) _bytes -= entry.bytes;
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
    final bytes = entry.bytes;
    if (bytes <= maxCachedBytes) {
      _cache[regionKey] = entry;
      _bytes += bytes;
      while (_cache.length > maxCachedRegions || _bytes > maxCachedBytes) {
        final first = _cache.keys.first;
        _bytes -= _cache.remove(first)!.bytes;
      }
    }
    return parts;
  }

  void clear() {
    _cache.clear();
    _recent.clear();
    _bytes = 0;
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
