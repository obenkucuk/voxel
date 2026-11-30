import 'dart:collection';
import 'dart:typed_data';

import 'package:collection/collection.dart';

import '../core/lru_cache.dart';
import '../core/voxel_bit_ops.dart';
import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';
import 'voxel_mesh_types.dart';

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
    entry.syncAndDiff(job);
    final parts = _meshRoundedRegionCached(job, _scratch, entry);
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
      colors = job.renderColors.isEmpty ? const {} : Map.of(job.renderColors),
      roundedSlices = List<Float32List>.filled(voxelRegionSize, _emptySlice),
      dirtyRoundedSlices = Uint8List(voxelRegionSize),
      _cachedChunks = List<VoxelChunkReader?>.filled(8, null),
      _cachedRevs = Int32List(8)..fillRange(0, 8, _revUninitialized),
      _cachedColorRevs = Int32List(8)..fillRange(0, 8, _revUninitialized);

  static final Float32List _emptySlice = Float32List(0);
  static const int _revEmpty = -1;
  static const int _revUninitialized = -2;

  final int width, height, depth, step;
  final bool rounded;
  final Map<int, int> colors;

  /// Core `32×32×32` block colors indexed by `x | (z << 5) | (y << 10)`.
  final source = Uint32List(voxelRegionSize * voxelRegionSize * voxelRegionSize);

  /// Core `32×32` X-occupancy bitmasks indexed by `(y << 5) | z`.
  final rowOcc = Uint32List(voxelRegionSize * voxelRegionSize);
  final List<Float32List> roundedSlices;
  final Uint8List dirtyRoundedSlices;
  final List<VoxelChunkReader?> _cachedChunks;
  final Int32List _cachedRevs;
  final Int32List _cachedColorRevs;
  bool valid = false, lastIncremental = false;
  int rebuiltSlices = 0;

  bool matches(VoxelMeshJob job) =>
      step == job.step &&
      width == job.width &&
      height == job.height &&
      depth == job.depth &&
      rounded == job.rounded &&
      ((colors.isEmpty && job.renderColors.isEmpty) || const MapEquality<int, int>().equals(colors, job.renderColors));

  int get bytes {
    var total =
        source.lengthInBytes + rowOcc.lengthInBytes + dirtyRoundedSlices.lengthInBytes + voxelRegionSize * 8 + 256;
    for (final slice in roundedSlices) {
      if (slice.isNotEmpty) {
        total += slice.lengthInBytes + 64;
      }
    }
    return total;
  }

  void resetIncrementalCounters() {
    rebuiltSlices = 0;
    dirtyRoundedSlices.fillRange(0, dirtyRoundedSlices.length, 0);
    lastIncremental = false;
  }

  /// Synchronizes [source] with the `2×2×2` core chunks of [job] in place,
  /// skipping unchanged [VoxelChunkReader]s in O(1) via identity (and revision
  /// for [VoxelChunk]), and marks dirty Y slices when the total changed cell
  /// count stays within [VoxelChange.maxTrackedCells].
  void syncAndDiff(VoxelMeshJob job) {
    resetIncrementalCounters();
    final wasValid = valid;
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    final maxX = (job.width - ox).clamp(0, voxelRegionSize);
    final maxY = (job.height - oy).clamp(0, voxelRegionSize);
    final maxZ = (job.depth - oz).clamp(0, voxelRegionSize);
    final baseCx = job.region.x * 2;
    final baseCy = job.region.y * 2;
    final baseCz = job.region.z * 2;

    var changedCount = 0;
    var exceeded = !wasValid;

    for (var cyOff = 0; cyOff < 2; cyOff++) {
      final y0 = cyOff << 4;
      if (y0 >= maxY) {
        for (var czOff = 0; czOff < 2; czOff++) {
          for (var cxOff = 0; cxOff < 2; cxOff++) {
            final slot = (cyOff << 2) | (czOff << 1) | cxOff;
            _cachedChunks[slot] = null;
            _cachedRevs[slot] = _revEmpty;
            _cachedColorRevs[slot] = _revUninitialized;
          }
        }
        continue;
      }
      final yEnd = maxY - y0 < 16 ? maxY - y0 : 16;
      for (var czOff = 0; czOff < 2; czOff++) {
        final z0 = czOff << 4;
        if (z0 >= maxZ) {
          for (var cxOff = 0; cxOff < 2; cxOff++) {
            final slot = (cyOff << 2) | (czOff << 1) | cxOff;
            _cachedChunks[slot] = null;
            _cachedRevs[slot] = _revEmpty;
            _cachedColorRevs[slot] = _revUninitialized;
          }
          continue;
        }
        final zEnd = maxZ - z0 < 16 ? maxZ - z0 : 16;
        for (var cxOff = 0; cxOff < 2; cxOff++) {
          final x0 = cxOff << 4;
          final slot = (cyOff << 2) | (czOff << 1) | cxOff;
          if (x0 >= maxX) {
            _cachedChunks[slot] = null;
            _cachedRevs[slot] = _revEmpty;
            _cachedColorRevs[slot] = _revUninitialized;
            continue;
          }
          final xEnd = maxX - x0 < 16 ? maxX - x0 : 16;
          final xValidMask = (1 << xEnd) - 1;
          final shiftedMask = xValidMask << x0;
          final clearShiftedMask = (~shiftedMask).toUnsigned(32);
          final chunk = job.chunkAt(baseCx + cxOff, baseCy + cyOff, baseCz + czOff);

          if (wasValid) {
            if (chunk == null) {
              if (_cachedChunks[slot] == null && _cachedRevs[slot] == _revEmpty) {
                continue;
              }
            } else if (identical(chunk, _cachedChunks[slot]) &&
                (chunk is! VoxelChunk || chunk.revision == _cachedRevs[slot])) {
              continue;
            }
          }

          if (chunk == null || (chunk is VoxelChunk && chunk.count == 0)) {
            for (var ly = 0; ly < yEnd; ly++) {
              final y = y0 + ly;
              final rowBase = y << 5;
              final yBase = (y << 10) | x0;
              var sliceDirty = false;
              for (var lz = 0; lz < zEnd; lz++) {
                final rowIdx = rowBase | (z0 + lz);
                var oldBits = (rowOcc[rowIdx] >>> x0) & xValidMask;
                if (oldBits == 0) continue;
                rowOcc[rowIdx] &= clearShiftedMask;
                final row = yBase | ((z0 + lz) << 5);
                sliceDirty = true;
                while (oldBits != 0) {
                  final lx = ctz32(oldBits);
                  oldBits &= oldBits - 1;
                  source[row + lx] = 0;
                  if (!exceeded && ++changedCount > VoxelChange.maxTrackedCells) {
                    exceeded = true;
                  }
                }
              }
              if (sliceDirty) dirtyRoundedSlices[y] = 1;
            }
            _cachedChunks[slot] = chunk;
            _cachedRevs[slot] = chunk is VoxelChunk ? chunk.revision : _revEmpty;
            _cachedColorRevs[slot] = _revUninitialized;
          } else {
            final occ = chunk.occupancy;
            final removalsOnly =
                wasValid &&
                identical(chunk, _cachedChunks[slot]) &&
                chunk is VoxelChunk &&
                chunk.colorWriteRevision == _cachedColorRevs[slot] &&
                occ != null;
            if (removalsOnly) {
              for (var ly = 0; ly < yEnd; ly++) {
                final y = y0 + ly;
                final rowBase = y << 5;
                final yBase = (y << 10) | x0;
                final localY = ly << 8;
                var sliceDirty = false;
                for (var lz = 0; lz < zEnd; lz++) {
                  final rowIdx = rowBase | (z0 + lz);
                  final oldBits = (rowOcc[rowIdx] >>> x0) & xValidMask;
                  if (oldBits == 0) continue;
                  final localRow = localY | (lz << 4);
                  final newBits = (occ.cells[localRow >> 5] >>> (localRow & 31)) & xValidMask;
                  var removed = oldBits & ~newBits;
                  if (removed == 0) continue;
                  rowOcc[rowIdx] = (rowOcc[rowIdx] & clearShiftedMask) | (newBits << x0);
                  final row = yBase | ((z0 + lz) << 5);
                  sliceDirty = true;
                  while (removed != 0) {
                    final lx = ctz32(removed);
                    removed &= removed - 1;
                    source[row + lx] = 0;
                    if (!exceeded && ++changedCount > VoxelChange.maxTrackedCells) {
                      exceeded = true;
                    }
                  }
                }
                if (sliceDirty) dirtyRoundedSlices[y] = 1;
              }
            } else if (occ != null) {
              for (var ly = 0; ly < yEnd; ly++) {
                final y = y0 + ly;
                final rowBase = y << 5;
                final yBase = (y << 10) | x0;
                final localY = ly << 8;
                var sliceDirty = false;
                for (var lz = 0; lz < zEnd; lz++) {
                  final rowIdx = rowBase | (z0 + lz);
                  final localRow = localY | (lz << 4);
                  final newBits = (occ.cells[localRow >> 5] >>> (localRow & 31)) & xValidMask;
                  final oldBits = (rowOcc[rowIdx] >>> x0) & xValidMask;
                  var union = newBits | oldBits;
                  if (union == 0) continue;
                  rowOcc[rowIdx] = (rowOcc[rowIdx] & clearShiftedMask) | (newBits << x0);
                  final row = yBase | ((z0 + lz) << 5);
                  while (union != 0) {
                    final lx = ctz32(union);
                    union &= union - 1;
                    final color = (newBits & (1 << lx)) != 0 ? chunk.get(localRow | lx) : 0;
                    final idx = row + lx;
                    if (source[idx] != color) {
                      source[idx] = color;
                      sliceDirty = true;
                      if (!exceeded && ++changedCount > VoxelChange.maxTrackedCells) {
                        exceeded = true;
                      }
                    }
                  }
                }
                if (sliceDirty) dirtyRoundedSlices[y] = 1;
              }
            } else if (chunk.isFullySolid) {
              if (chunk is VoxelChunk && chunk.storageMode == VoxelStorageMode.uniform) {
                final uniformColor = chunk.get(0);
                for (var ly = 0; ly < yEnd; ly++) {
                  final y = y0 + ly;
                  final rowBase = y << 5;
                  final yBase = (y << 10) | x0;
                  var sliceDirty = false;
                  for (var lz = 0; lz < zEnd; lz++) {
                    final rowIdx = rowBase | (z0 + lz);
                    rowOcc[rowIdx] = (rowOcc[rowIdx] & clearShiftedMask) | shiftedMask;
                    final row = yBase | ((z0 + lz) << 5);
                    if (exceeded) {
                      source.fillRange(row, row + xEnd, uniformColor);
                      sliceDirty = true;
                    } else {
                      for (var lx = 0; lx < xEnd; lx++) {
                        final idx = row + lx;
                        if (source[idx] != uniformColor) {
                          source[idx] = uniformColor;
                          sliceDirty = true;
                          if (++changedCount > VoxelChange.maxTrackedCells) {
                            exceeded = true;
                          }
                        }
                      }
                    }
                  }
                  if (sliceDirty) dirtyRoundedSlices[y] = 1;
                }
              } else {
                for (var ly = 0; ly < yEnd; ly++) {
                  final y = y0 + ly;
                  final rowBase = y << 5;
                  final yBase = (y << 10) | x0;
                  final localY = ly << 8;
                  var sliceDirty = false;
                  for (var lz = 0; lz < zEnd; lz++) {
                    final rowIdx = rowBase | (z0 + lz);
                    rowOcc[rowIdx] = (rowOcc[rowIdx] & clearShiftedMask) | shiftedMask;
                    final row = yBase | ((z0 + lz) << 5);
                    final localRow = localY | (lz << 4);
                    for (var lx = 0; lx < xEnd; lx++) {
                      final color = chunk.get(localRow | lx);
                      final idx = row + lx;
                      if (source[idx] != color) {
                        source[idx] = color;
                        sliceDirty = true;
                        if (!exceeded && ++changedCount > VoxelChange.maxTrackedCells) {
                          exceeded = true;
                        }
                      }
                    }
                  }
                  if (sliceDirty) dirtyRoundedSlices[y] = 1;
                }
              }
            } else {
              for (var ly = 0; ly < yEnd; ly++) {
                final y = y0 + ly;
                final rowBase = y << 5;
                final yBase = (y << 10) | x0;
                final localY = ly << 8;
                var sliceDirty = false;
                for (var lz = 0; lz < zEnd; lz++) {
                  final rowIdx = rowBase | (z0 + lz);
                  final row = yBase | ((z0 + lz) << 5);
                  final localRow = localY | (lz << 4);
                  var newBits = 0;
                  for (var lx = 0; lx < xEnd; lx++) {
                    final color = chunk.get(localRow | lx);
                    if (color != 0) newBits |= 1 << lx;
                    final idx = row + lx;
                    if (source[idx] != color) {
                      source[idx] = color;
                      sliceDirty = true;
                      if (!exceeded && ++changedCount > VoxelChange.maxTrackedCells) {
                        exceeded = true;
                      }
                    }
                  }
                  rowOcc[rowIdx] = (rowOcc[rowIdx] & clearShiftedMask) | (newBits << x0);
                }
                if (sliceDirty) dirtyRoundedSlices[y] = 1;
              }
            }
            _cachedChunks[slot] = chunk;
            _cachedRevs[slot] = chunk is VoxelChunk ? chunk.revision : 0;
            _cachedColorRevs[slot] = chunk is VoxelChunk ? chunk.colorWriteRevision : _revUninitialized;
          }
        }
      }
    }

    if (exceeded) {
      valid = false;
      lastIncremental = false;
    } else {
      lastIncremental = true;
    }
  }
}
