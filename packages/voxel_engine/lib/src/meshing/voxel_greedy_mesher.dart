part of 'voxel_mesher.dart';

/// Consecutive set bits starting at [start] (`0..63`) in a 2-word row.
int _runLength64(int w0, int w1, int start) {
  if (start < 32) {
    final shifted = w0 >>> start;
    final inv = (~shifted).toUnsigned(32);
    final first = inv == 0 ? 32 : _ctz32(inv);
    if (start + first == 32 && (w1 & 1) != 0) {
      final inv1 = (~w1).toUnsigned(32);
      return first + (inv1 == 0 ? 32 : _ctz32(inv1));
    }
    return first;
  }
  final shifted = w1 >>> (start - 32);
  final inv = (~shifted).toUnsigned(32);
  return inv == 0 ? 32 : _ctz32(inv);
}

/// Bitmask for [count] consecutive bits (`1..32`) starting at [start] (`0..31`).
int _bitRange32(int start, int count) => count == 32 ? 0xffffffff : (((1 << count) - 1) << start).toUnsigned(32);

/// Direct 32³ single-32-bit-word binary greedy mesher for sharp unjointed
/// regions (`!job.rounded && !job.connectors`). Bypasses the 66³ separable
/// joint expansion and emits shader-compatible subcell coordinates at pitch 1.
List<VoxelMeshPart> _meshDirectSharpFaces(VoxelMeshJob job, _CompositeScratch scratch) {
  if (job.isFullyOccluded) return [];
  scratch.loadDirectBlocks(job);
  const b = _CompositeScratch.b;
  const sliceStride = b * b;
  const strides = [1, sliceStride, b];
  final limits = <int>[
    (job.width - job.region.x * voxelRegionSize).clamp(0, voxelRegionSize),
    (job.height - job.region.y * voxelRegionSize).clamp(0, voxelRegionSize),
    (job.depth - job.region.z * voxelRegionSize).clamp(0, voxelRegionSize),
  ];
  scratch.buildDirectOccupancy(limits[0], limits[1], limits[2]);
  final writer = _MeshWriter(job.renderColors, kind: VoxelMeshKind.faces);
  final blocks = scratch._blocks;
  final mask = scratch.faceMask;
  final rows = scratch.directRows;
  final occupancyAxes = [scratch.directOccupiedY, scratch.directOccupiedZ, scratch.directOccupiedX];

  for (var axis = 0; axis < 3; axis++) {
    final u = (axis + 1) % 3, v = (axis + 2) % 3;
    final nv = limits[v], np = limits[axis];
    final duStride = strides[u], dvStride = strides[v];
    final occupied = occupancyAxes[axis];
    for (final sign in const [-1, 1]) {
      final planeOffset = sign > 0 ? 1 : 0;
      for (var plane = 0; plane < np; plane++) {
        final base = 1 + b + sliceStride + plane * strides[axis];
        var filled = 0;
        for (var j = 0; j < nv; j++) {
          final source = base + j * dvStride;
          final row = j * voxelRegionSize;
          final bitsRow = (j + 1) * b + plane + 1;
          var bits = (occupied[bitsRow] & ~occupied[bitsRow + sign]).toUnsigned(32);
          rows[j] = bits;
          filled |= bits;
          while (bits != 0) {
            final i = _ctz32(bits);
            mask[row + i] = blocks[source + i * duStride];
            bits &= bits - 1;
          }
        }
        if (filled == 0) continue;
        final subcellPlane = plane * 2 + planeOffset;
        for (var j = 0; j < nv; j++) {
          final rowBase = j * voxelRegionSize;
          while (rows[j] != 0) {
            final rowBits = rows[j];
            final i = _ctz32(rowBits);
            final color = mask[rowBase + i];
            final shifted = rowBits >>> i;
            final inv = (~shifted).toUnsigned(32);
            final maxW = inv == 0 ? 32 - i : _ctz32(inv);
            var w = 1;
            while (w < maxW && mask[rowBase + i + w] == color) {
              w++;
            }
            final bitMask = _bitRange32(i, w);
            var h = 1;
            height:
            while (j + h < nv) {
              if ((rows[j + h] & bitMask) != bitMask) break;
              final nextRow = (j + h) * voxelRegionSize + i;
              for (var k = 0; k < w; k++) {
                if (mask[nextRow + k] != color) break height;
              }
              h++;
            }
            writer.quad(axis, sign, subcellPlane, i * 2, j * 2, w * 2, h * 2, color);
            final clear = ~bitMask;
            for (var y = 0; y < h; y++) {
              rows[j + y] &= clear;
            }
          }
        }
      }
    }
  }
  return writer.finish();
}

List<VoxelMeshPart> _meshFaces(
  VoxelMeshJob job,
  _CompositeScratch scratch, {
  bool backing = false,
  _RegionMeshCache? cache,
}) {
  if (job.isFullyOccluded) return [];
  const n = voxelRegionSize * 2;
  const padded = n + 2;
  const sliceStride = padded * padded;
  // Expansion clips source occupancy to the board. Its unused tail is air;
  // retain the mask's fixed row stride while excluding that tail from scans.
  final limits = <int>[
    (job.width - job.region.x * voxelRegionSize).clamp(0, voxelRegionSize) * 2,
    (job.height - job.region.y * voxelRegionSize).clamp(0, voxelRegionSize) * 2,
    (job.depth - job.region.z * voxelRegionSize).clamp(0, voxelRegionSize) * 2,
  ];

  Uint32List? cells;
  if (backing) {
    if (cache != null && cache.valid) {
      scratch.loadBlocksOnly(job);
      final changed = cache.findChangedBlocks(scratch._blocks);
      if (changed != null) {
        cache.applyIncrementalBackingDelta(changed, scratch._blocks);
      } else {
        cache.invalidate();
        scratch.buildBackingOccupancy(job, limits[0], limits[1], limits[2], blocksLoaded: true);
      }
    } else {
      cache?.resetIncrementalCounters();
      scratch.buildBackingOccupancy(job, limits[0], limits[1], limits[2]);
    }
    if (cache != null && !cache.valid) {
      cache.occupancy[0].setAll(0, scratch.occupiedY);
      cache.occupancy[1].setAll(0, scratch.occupiedZ);
      cache.occupancy[2].setAll(0, scratch.occupiedX);
    }
  } else {
    if (cache != null && cache.valid) {
      scratch.loadBlocksOnly(job, downsample: job.step > 1);
      final changed = cache.findChangedBlocks(scratch._blocks);
      if (changed != null && identical(scratch._expandedOwner, cache)) {
        cells = scratch.expandIncremental(cache, changed);
        cache.applyIncrementalDelta(changed, cells);
      } else if (changed != null) {
        cells = scratch.expand(
          job,
          roundedBacking: false,
          blocksLoaded: true,
          owner: cache,
          nx: limits[0],
          ny: limits[1],
          nz: limits[2],
        );
        cache.applyIncrementalDelta(changed, cells);
      } else {
        cache.invalidate();
        cells = scratch.expand(
          job,
          roundedBacking: false,
          blocksLoaded: true,
          owner: cache,
          buildOccupancy: true,
          nx: limits[0],
          ny: limits[1],
          nz: limits[2],
        );
      }
    } else {
      cache?.resetIncrementalCounters();
      cells = scratch.expand(
        job,
        roundedBacking: false,
        owner: cache,
        buildOccupancy: true,
        nx: limits[0],
        ny: limits[1],
        nz: limits[2],
      );
    }
    if (cache != null && !cache.valid) {
      cache.occupancy[0].setAll(0, scratch.occupiedY);
      cache.occupancy[1].setAll(0, scratch.occupiedZ);
      cache.occupancy[2].setAll(0, scratch.occupiedX);
    }
  }
  final writer = _MeshWriter(
    backing ? const {} : job.renderColors,
    kind: backing ? VoxelMeshKind.backingFaces : VoxelMeshKind.faces,
  );
  final mask = scratch.faceMask;
  const strides = [1, sliceStride, padded];
  final rows = scratch.faceRows;
  final occupancyAxes = cache?.occupancy ?? [scratch.occupiedY, scratch.occupiedZ, scratch.occupiedX];

  for (var axis = 0; axis < 3; axis++) {
    final u = (axis + 1) % 3, v = (axis + 2) % 3;
    final nv = limits[v], np = limits[axis];
    for (final sign in const [-1, 1]) {
      for (var plane = 0; plane < np; plane++) {
        final slot = axis * 128 + (sign > 0 ? 64 : 0) + plane;
        if (cache != null && cache.valid && cache.dirtyPlanes[slot] == 0) {
          writer.append(cache.planes[slot]);
          continue;
        }
        if (cache != null) cache.rebuiltPlanes++;
        final planeWriter = cache == null
            ? writer
            : _MeshWriter(writer.renderColors, kind: writer.kind, initialCapacity: 16);
        final base = 1 + padded + sliceStride + plane * strides[axis];
        final duStride = strides[u], dvStride = strides[v];
        final occupied = occupancyAxes[axis];
        var filled = 0;
        if (backing) {
          for (var j = 0; j < nv; j++) {
            final bitsRow = ((j + 1) * padded + plane + 1) * 2;
            final b0 = (occupied[bitsRow] & ~occupied[bitsRow + sign * 2]).toUnsigned(32);
            final b1 = (occupied[bitsRow + 1] & ~occupied[bitsRow + 1 + sign * 2]).toUnsigned(32);
            rows[j * 2] = b0;
            rows[j * 2 + 1] = b1;
            filled |= b0 | b1;
          }
        } else {
          for (var j = 0; j < nv; j++) {
            final source = base + j * dvStride;
            final row = j * n;
            final bitsRow = ((j + 1) * padded + plane + 1) * 2;
            for (var word = 0; word < 2; word++) {
              var bits = (occupied[bitsRow + word] & ~occupied[bitsRow + word + sign * 2]).toUnsigned(32);
              rows[j * 2 + word] = bits;
              filled |= bits;
              while (bits != 0) {
                final i = _ctz32(bits) + word * 32;
                mask[row + i] = cells![source + i * duStride];
                bits &= bits - 1;
              }
            }
          }
        }
        // Preserve traversal/rectangle order in nonempty planes.
        if (filled == 0) {
          if (cache != null) cache.planes[slot] = const [];
          continue;
        }
        if (backing) {
          final subcellPlane = plane + (sign > 0 ? 1 : 0);
          for (var j = 0; j < nv; j++) {
            final rowSlot = j * 2;
            while (true) {
              final w0 = rows[rowSlot];
              final int i;
              if (w0 != 0) {
                i = _ctz32(w0);
              } else {
                final w1 = rows[rowSlot + 1];
                if (w1 == 0) break;
                i = 32 + _ctz32(w1);
              }
              final w = _runLength64(w0, rows[rowSlot + 1], i);
              final end = i + w;
              final mask0 = i < 32 ? _bitRange32(i, (end < 32 ? end : 32) - i) : 0;
              final mask1 = end > 32 ? _bitRange32(i > 32 ? i - 32 : 0, end - (i > 32 ? i : 32)) : 0;
              var h = 1;
              while (j + h < nv) {
                final r = (j + h) * 2;
                if ((rows[r] & mask0) != mask0 || (rows[r + 1] & mask1) != mask1) {
                  break;
                }
                h++;
              }
              planeWriter.quad(axis, sign, subcellPlane, i, j, w, h, voxelFillerColor);
              final clear0 = ~mask0;
              final clear1 = ~mask1;
              for (var y = 0; y < h; y++) {
                final r = (j + y) * 2;
                rows[r] &= clear0;
                rows[r + 1] &= clear1;
              }
            }
          }
        } else {
          final subcellPlane = plane + (sign > 0 ? 1 : 0);
          for (var j = 0; j < nv; j++) {
            final rowSlot = j * 2;
            final rowBase = j * n;
            while (true) {
              final w0 = rows[rowSlot];
              final int i;
              if (w0 != 0) {
                i = _ctz32(w0);
              } else {
                final w1 = rows[rowSlot + 1];
                if (w1 == 0) break;
                i = 32 + _ctz32(w1);
              }
              final color = mask[rowBase + i];
              final maxW = _runLength64(w0, rows[rowSlot + 1], i);
              var w = 1;
              while (w < maxW && mask[rowBase + i + w] == color) {
                w++;
              }
              final end = i + w;
              final mask0 = i < 32 ? _bitRange32(i, (end < 32 ? end : 32) - i) : 0;
              final mask1 = end > 32 ? _bitRange32(i > 32 ? i - 32 : 0, end - (i > 32 ? i : 32)) : 0;
              var h = 1;
              height:
              while (j + h < nv) {
                final r = (j + h) * 2;
                if ((rows[r] & mask0) != mask0 || (rows[r + 1] & mask1) != mask1) {
                  break;
                }
                final nextRow = (j + h) * n + i;
                for (var k = 0; k < w; k++) {
                  if (mask[nextRow + k] != color) break height;
                }
                h++;
              }
              planeWriter.quad(axis, sign, subcellPlane, i, j, w, h, color);
              final clear0 = ~mask0;
              final clear1 = ~mask1;
              for (var y = 0; y < h; y++) {
                final r = (j + y) * 2;
                rows[r] &= clear0;
                rows[r + 1] &= clear1;
              }
            }
          }
        }
        if (cache != null) {
          final parts = planeWriter.finish();
          cache.planes[slot] = parts;
          writer.append(parts);
        }
      }
    }
  }
  return [...writer.finish(), if (backing) ..._meshBackingCaps(job, scratch, cache: cache)];
}
