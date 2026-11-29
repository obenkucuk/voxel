import 'dart:collection';
import 'dart:typed_data';

import 'package:collection/collection.dart';

import '../core/voxel_model.dart';
import '../shape/voxel_backing_junction.dart';
import '../shape/voxel_backing_strips.dart';
import '../shape/voxel_block_shape.dart';
import '../shape/voxel_rounded_occlusion.dart';
import 'voxel_mesh_types.dart';
export 'voxel_mesh_types.dart';

part 'voxel_backing_mesher.dart';
part 'voxel_greedy_mesher.dart';
part 'voxel_mesher_scratch.dart';
part 'voxel_mesher_writer.dart';
part 'voxel_rounded_mesher.dart';

int _ctz32(int bits) => (bits & -bits).toUnsigned(32).bitLength - 1;

final _statelessScratch = _CompositeScratch();

/// O(region volume + output faces), O(region volume + output) space.
/// Each directional mask is reused. Greedy rectangles merge only equal colors.
/// Alternating cube/joint spans make the adjacency rule geometric; all shared
/// internal faces are removed before any records are sent to the GPU.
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
      seamBackingEnabled: job.seamBackingEnabled,
    );
  }
  if (job.rounded) {
    // Rounded cubes retain their buried grooves unless the opaque backing
    // closes all routes into a fully solid neighborhood. Six occupied face
    // neighbors alone cannot prove that: diagonal seam channels may be open.
    if (job.seamBackingEnabled && job.isFullyOccluded) return [];
    final backing = job.seamBackingEnabled ? _meshFaces(job, scratch, backing: true) : const <VoxelMeshPart>[];
    return [..._meshRoundedRegion(job, scratch), ...backing];
  }
  return _meshDirectSharpFaces(job, scratch);
}

/// Worker-owned, bounded reuse for frequently edited regions at supported detail levels.
/// Actual source/halo values are compared, so skipped jobs, replacements and
/// unknown edits cannot leave stale geometry. Output buffers never alias cache.
class VoxelMesher {
  VoxelMesher({this.maxCachedBytes = 8 * 1024 * 1024, this.maxCachedRegions = 8});
  final int maxCachedBytes, maxCachedRegions;
  final _scratch = _CompositeScratch();
  final LinkedHashMap<ChunkKey, _RegionMeshCache> _cache = LinkedHashMap();
  final LinkedHashSet<ChunkKey> _recent = LinkedHashSet();
  int _bytes = 0, _full = 0, _incremental = 0, _planes = 0, _rows = 0;

  Map<String, int> get measurementStats => {
    'mesherCachedRegions': _cache.length,
    'mesherCacheBytesEstimate': _bytes,
    'mesherFullBuilds': _full,
    'mesherIncrementalUpdates': _incremental,
    'mesherRebuiltFacePlanes': _planes,
    'mesherRebuiltCapRows': _rows,
  };

  List<VoxelMeshPart> mesh(VoxelMeshJob job) {
    var entry = _cache.remove(job.region);
    if (entry != null) _bytes -= entry.bytes;
    final supported = job.step == 1 && job.seamBackingEnabled && job.rounded && !job.isFullyOccluded;
    if (!supported || maxCachedRegions <= 0 || maxCachedBytes <= 0) {
      _recent.remove(job.region);
      _full++;
      return _meshRegionWithScratch(job, _scratch);
    }
    final seen = _recent.remove(job.region);
    _recent.add(job.region);
    while (_recent.length > 64) {
      _recent.remove(_recent.first);
    }
    // Cold scene loading stays on the existing path. Only a region requested
    // again earns cache storage; active regions then remain in the bounded LRU.
    if (!seen && entry == null) {
      _full++;
      return _meshRegionWithScratch(job, _scratch);
    }
    if (entry == null || !entry.matches(job)) entry = _RegionMeshCache(job);
    final faces = _meshFaces(job, _scratch, backing: job.rounded, cache: entry);
    entry.source.setAll(0, _scratch._blocks);
    if (job.step == 2) {
      // Sharp faces use a fine halo, while caps sample entire coarse cells.
      // Keep their occupancy histories independent at region boundaries.
      _scratch.loadRoundedBlocksOnly(job, job.step);
      entry.updateCoarseCapRows(_scratch._blocks);
    }
    final parts = job.rounded
        ? [..._meshRoundedRegion(job, _scratch, cache: entry), ...faces]
        : [...faces, ..._meshBackingCaps(job, _scratch, cache: entry)];
    if (entry.lastIncremental) {
      _incremental++;
    } else {
      _full++;
    }
    _planes += entry.rebuiltPlanes;
    _rows += entry.rebuiltRows;
    entry.valid = true;
    final bytes = entry.bytes;
    if (bytes <= maxCachedBytes) {
      _cache[job.region] = entry;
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
    _scratch._expandedOwner = null;
    _bytes = 0;
  }
}

class _CapRow {
  _CapRow(this.parts, this.strips);
  final List<VoxelMeshPart> parts;
  // Pairs of immutable strip-kind ID and packed transverse/span coordinates.
  final Uint32List strips;
}

class _RegionMeshCache {
  _RegionMeshCache(VoxelMeshJob job)
    : width = job.width,
      height = job.height,
      depth = job.depth,
      rounded = job.rounded,
      step = job.step,
      capOccupancy = job.step == 2 ? Uint8List(_CompositeScratch.b * _CompositeScratch.b * _CompositeScratch.b) : null,
      colors = Map.of(job.renderColors),
      roundedSlices = job.rounded ? List<List<VoxelMeshPart>>.generate(voxelRegionSize, (_) => const []) : null,
      dirtyRoundedSlices = job.rounded ? Uint8List(voxelRegionSize) : null;
  final int width, height, depth, step;
  final Uint8List? capOccupancy;
  final bool rounded;
  final Map<int, int> colors;
  final source = Uint32List(_CompositeScratch.b * _CompositeScratch.b * _CompositeScratch.b);
  // Same Y/Z/X orientation as the full greedy face pass.
  final occupancy = List.generate(3, (_) => Uint32List(_CompositeScratch.s * _CompositeScratch.s * 2));
  final planes = List<List<VoxelMeshPart>>.generate(384, (_) => const []);
  final rows = List<_CapRow?>.filled(1024, null);
  final List<List<VoxelMeshPart>>? roundedSlices;
  final dirtyPlanes = Uint8List(384), dirtyRows = Uint8List(1024);
  final Uint8List? dirtyRoundedSlices;
  bool valid = false, lastIncremental = false;
  int rebuiltPlanes = 0, rebuiltRows = 0;

  bool matches(VoxelMeshJob job) =>
      step == job.step &&
      width == job.width &&
      height == job.height &&
      depth == job.depth &&
      rounded == job.rounded &&
      const MapEquality<int, int>().equals(colors, job.renderColors);

  int get bytes {
    var total =
        source.lengthInBytes +
        (capOccupancy?.lengthInBytes ?? 0) +
        3 * occupancy.first.lengthInBytes +
        dirtyPlanes.lengthInBytes +
        dirtyRows.lengthInBytes +
        (dirtyRoundedSlices?.lengthInBytes ?? 0) +
        1408 * 8 +
        512;
    for (final plane in planes) {
      for (final part in plane) {
        total += part.gpuBytes + 64;
      }
    }
    for (final row in rows) {
      if (row == null) continue;
      total += row.strips.lengthInBytes + 96;
      for (final part in row.parts) {
        total += part.gpuBytes + 64;
      }
    }
    if (roundedSlices != null) {
      total += voxelRegionSize * 8;
      for (final slice in roundedSlices!) {
        for (final part in slice) {
          total += part.gpuBytes + 64;
        }
      }
    }
    return total;
  }

  void updateCoarseCapRows(Uint32List blocks) {
    final previous = capOccupancy!;
    const b = _CompositeScratch.b;
    for (var index = 0; index < blocks.length; index++) {
      final occupied = blocks[index] == 0 ? 0 : 1;
      if (previous[index] == occupied) continue;
      previous[index] = occupied;
      final y = index ~/ (b * b) - 1, z = index ~/ b % b - 1;
      for (var cy = y - 1; cy <= y + 1; cy++) {
        if (cy < 0 || cy >= voxelRegionSize) continue;
        for (var cz = z - 1; cz <= z + 1; cz++) {
          if (cz >= 0 && cz < voxelRegionSize) {
            dirtyRows[cy * voxelRegionSize + cz] = 1;
          }
        }
      }
    }
  }

  void resetIncrementalCounters() {
    rebuiltPlanes = rebuiltRows = 0;
    dirtyPlanes.fillRange(0, dirtyPlanes.length, 0);
    dirtyRows.fillRange(0, dirtyRows.length, 0);
    dirtyRoundedSlices?.fillRange(0, dirtyRoundedSlices!.length, 0);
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

  void applyIncrementalDelta(List<int> changed, Uint32List cells) {
    _applyIncrementalDeltaImpl(changed, cells: cells);
  }

  void applyIncrementalBackingDelta(List<int> changed, Uint32List blocks) {
    _applyIncrementalDeltaImpl(changed, blocks: blocks);
  }

  void _applyIncrementalDeltaImpl(List<int> changed, {Uint32List? cells, Uint32List? blocks}) {
    lastIncremental = true;
    const b = _CompositeScratch.b, s = _CompositeScratch.s;
    void bit(Uint32List words, int slot, int shift, bool occupied) {
      final mask = 1 << shift;
      words[slot] = (occupied ? words[slot] | mask : words[slot] & ~mask).toUnsigned(32);
    }

    bool isSubcellOccupied(int qx, int qy, int qz) {
      if (cells != null) {
        return cells[qx + 1 + (qz + 1) * s + (qy + 1) * s * s] != 0;
      }
      final bx = (qx + 2) >> 1;
      final by = (qy + 2) >> 1;
      final bz = (qz + 2) >> 1;
      final dxMax = qx & 1;
      final dyMax = qy & 1;
      final dzMax = qz & 1;
      final base = bx + bz * b + by * b * b;
      if (blocks![base] == 0) return false;
      if ((dxMax | dyMax | dzMax) == 0) return true;
      for (var dy = 0; dy <= dyMax; dy++) {
        final yOff = base + dy * b * b;
        for (var dz = 0; dz <= dzMax; dz++) {
          final zOff = yOff + dz * b;
          for (var dx = 0; dx <= dxMax; dx++) {
            if (blocks[zOff + dx] == 0) return false;
          }
        }
      }
      return true;
    }

    for (final index in changed) {
      final x = index % b - 1, z = (index ~/ b) % b - 1, y = index ~/ (b * b) - 1;
      for (var p = x * 2 - 2; p <= x * 2 + 2; p++) {
        if (p < 0 || p >= 64) continue;
        dirtyPlanes[p] = 1;
        dirtyPlanes[64 + p] = 1;
      }
      for (var p = y * 2 - 2; p <= y * 2 + 2; p++) {
        if (p < 0 || p >= 64) continue;
        dirtyPlanes[128 + p] = 1;
        dirtyPlanes[192 + p] = 1;
      }
      for (var p = z * 2 - 2; p <= z * 2 + 2; p++) {
        if (p < 0 || p >= 64) continue;
        dirtyPlanes[256 + p] = 1;
        dirtyPlanes[320 + p] = 1;
      }
      for (var cy = y - 1; cy <= y + 1; cy++) {
        if (cy < 0 || cy >= 32) continue;
        dirtyRoundedSlices?[cy] = 1;
        for (var cz = z - 1; cz <= z + 1; cz++) {
          if (cz >= 0 && cz < 32) dirtyRows[cy * 32 + cz] = 1;
        }
      }
      for (var qy = y * 2 - 1; qy <= y * 2 + 1; qy++) {
        if (qy < -1 || qy > 64) continue;
        for (var qz = z * 2 - 1; qz <= z * 2 + 1; qz++) {
          if (qz < -1 || qz > 64) continue;
          for (var qx = x * 2 - 1; qx <= x * 2 + 1; qx++) {
            if (qx < -1 || qx > 64) continue;
            final occupied = isSubcellOccupied(qx, qy, qz);
            if (qx >= 0 && qx < 64) {
              bit(occupancy[2], ((qy + 1) * s + qz + 1) * 2 + (qx >> 5), qx & 31, occupied);
            }
            if (qy >= 0 && qy < 64) {
              bit(occupancy[0], ((qz + 1) * s + qx + 1) * 2 + (qy >> 5), qy & 31, occupied);
            }
            if (qz >= 0 && qz < 64) {
              bit(occupancy[1], ((qx + 1) * s + qy + 1) * 2 + (qz >> 5), qz & 31, occupied);
            }
          }
        }
      }
    }
  }
}
