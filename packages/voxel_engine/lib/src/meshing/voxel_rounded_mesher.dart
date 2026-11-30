part of 'voxel_mesher.dart';

/// Rounded facades expose grooves between otherwise buried cells. Emit boxes
/// in bounded region batches.
List<VoxelMeshPart> _meshRoundedRegion(VoxelMeshJob job, _CompositeScratch scratch) {
  // Snapshot neighborhoods have a 16-cell halo. Larger rounded samples
  // would miss neighbor occupancy beyond that halo.
  final step = job.step.clamp(1, 16);
  if (step == 1) {
    return _meshRoundedStep1Direct(job, scratch);
  }
  final cubes = _MeshWriter(job.renderColors, kind: VoxelMeshKind.roundedCubes);
  final ox = job.region.x * voxelRegionSize;
  final oy = job.region.y * voxelRegionSize;
  final oz = job.region.z * voxelRegionSize;
  scratch.loadRoundedBlocksOnly(job, step);
  const b = _CompositeScratch.b;
  const sliceStride = b * b;
  final blocks = scratch._blocks;
  final renderColors = job.renderColors;
  final hasRenderColors = renderColors.isNotEmpty;

  for (var y = 0; y < voxelRegionSize && oy + y < job.height; y += step) {
    final yOff = (y + 1) * sliceStride;
    for (var z = 0; z < voxelRegionSize && oz + z < job.depth; z += step) {
      final rowOff = yOff + (z + 1) * b + 1;
      for (var x = 0; x < voxelRegionSize && ox + x < job.width; x += step) {
        final color = blocks[rowOff + x];
        if (color == 0) continue;
        final sx = (job.width - ox - x).clamp(1, step);
        final sy = (job.height - oy - y).clamp(1, step);
        final sz = (job.depth - oz - z).clamp(1, step);
        final outColor = hasRenderColors ? (renderColors[color] ?? color) : color;
        cubes.record(VoxelMeshRecord.packRoundedWord0(x, y, z, sx, sy), VoxelMeshRecord.packRoundedWord1(outColor, sz));
      }
    }
  }
  return cubes.finish();
}

/// Fast uncached step-1 rounded mesher reading directly from the `2×2×2` core
/// chunks (using occupancy bitmasks when available) into a reusable flat buffer.
List<VoxelMeshPart> _meshRoundedStep1Direct(VoxelMeshJob job, _CompositeScratch scratch) {
  final ox = job.region.x * voxelRegionSize;
  final oy = job.region.y * voxelRegionSize;
  final oz = job.region.z * voxelRegionSize;
  final maxX = (job.width - ox).clamp(0, voxelRegionSize);
  final maxY = (job.height - oy).clamp(0, voxelRegionSize);
  final maxZ = (job.depth - oz).clamp(0, voxelRegionSize);
  if (maxX == 0 || maxY == 0 || maxZ == 0) return const [];

  final baseCx = job.region.x * 2;
  final baseCy = job.region.y * 2;
  final baseCz = job.region.z * 2;
  final renderColors = job.renderColors;
  final hasRenderColors = renderColors.isNotEmpty;
  final out = scratch._roundedOut;
  var cursor = 0;

  final run0 = maxX < 16 ? maxX : 16;
  final run1 = maxX > 16 ? maxX - 16 : 0;
  final mask0 = (1 << run0) - 1;
  final mask1 = run1 > 0 ? (1 << run1) - 1 : 0;

  for (var y = 0; y < maxY; y++) {
    final cy = baseCy + (y >> 4);
    final localY = (y & 15) << 8;
    final posY = y << 5;
    for (var z = 0; z < maxZ; z++) {
      final cz = baseCz + (z >> 4);
      final localRow = localY | ((z & 15) << 4);
      final posYZ = posY | (z << 10);

      final c0 = job.chunkAt(baseCx, cy, cz);
      if (c0 != null) {
        final occ = c0.occupancy;
        if (occ != null) {
          var bits = (occ.cells[localRow >> 5] >>> (localRow & 31)) & mask0;
          while (bits != 0) {
            final lx = ctz32(bits);
            bits &= bits - 1;
            final color = c0.get(localRow | lx);
            final outColor = hasRenderColors ? (renderColors[color] ?? color) : color;
            out[cursor] = (posYZ | lx | VoxelMeshRecord.unitRoundedXYBits).toUnsigned(32);
            out[cursor + 1] = ((outColor & 0xFFFFFF) | VoxelMeshRecord.unitRoundedZBits).toUnsigned(32);
            cursor += 2;
          }
        } else {
          for (var lx = 0; lx < run0; lx++) {
            final color = c0.get(localRow | lx);
            if (color == 0) continue;
            final outColor = hasRenderColors ? (renderColors[color] ?? color) : color;
            out[cursor] = (posYZ | lx | VoxelMeshRecord.unitRoundedXYBits).toUnsigned(32);
            out[cursor + 1] = ((outColor & 0xFFFFFF) | VoxelMeshRecord.unitRoundedZBits).toUnsigned(32);
            cursor += 2;
          }
        }
      }

      if (run1 > 0) {
        final c1 = job.chunkAt(baseCx + 1, cy, cz);
        if (c1 != null) {
          final occ = c1.occupancy;
          if (occ != null) {
            var bits = (occ.cells[localRow >> 5] >>> (localRow & 31)) & mask1;
            while (bits != 0) {
              final lx = ctz32(bits);
              bits &= bits - 1;
              final color = c1.get(localRow | lx);
              final outColor = hasRenderColors ? (renderColors[color] ?? color) : color;
              out[cursor] = (posYZ | (16 + lx) | VoxelMeshRecord.unitRoundedXYBits).toUnsigned(32);
              out[cursor + 1] = ((outColor & 0xFFFFFF) | VoxelMeshRecord.unitRoundedZBits).toUnsigned(32);
              cursor += 2;
            }
          } else {
            for (var lx = 0; lx < run1; lx++) {
              final color = c1.get(localRow | lx);
              if (color == 0) continue;
              final outColor = hasRenderColors ? (renderColors[color] ?? color) : color;
              out[cursor] = (posYZ | (16 + lx) | VoxelMeshRecord.unitRoundedXYBits).toUnsigned(32);
              out[cursor + 1] = ((outColor & 0xFFFFFF) | VoxelMeshRecord.unitRoundedZBits).toUnsigned(32);
              cursor += 2;
            }
          }
        }
      }
    }
  }

  if (cursor == 0) return const [];
  return [VoxelMeshPart(out.sublist(0, cursor), kind: VoxelMeshKind.roundedCubes)];
}

/// Incremental step-1 rounded mesher backed by [_RegionMeshCache]. Rebuilds
/// only dirty Y slices into a scratch buffer and assembles the owned output
/// buffer in a single exact-sized allocation.
List<VoxelMeshPart> _meshRoundedRegionCached(VoxelMeshJob job, _CompositeScratch scratch, _RegionMeshCache cache) {
  final ox = job.region.x * voxelRegionSize;
  final oy = job.region.y * voxelRegionSize;
  final oz = job.region.z * voxelRegionSize;
  final maxX = (job.width - ox).clamp(0, voxelRegionSize);
  final maxY = (job.height - oy).clamp(0, voxelRegionSize);
  final maxZ = (job.depth - oz).clamp(0, voxelRegionSize);

  final slices = cache.roundedSlices;
  final dirtySlices = cache.dirtyRoundedSlices;
  final source = cache.source;
  final rowOcc = cache.rowOcc;
  final sliceBuf = scratch._roundedSliceBuf;
  final renderColors = job.renderColors;
  final hasRenderColors = renderColors.isNotEmpty;
  final isValid = cache.valid;
  final xMask = maxX >= 32 ? 0xFFFFFFFF : (1 << maxX) - 1;

  var totalWords = 0;
  for (var y = 0; y < maxY; y++) {
    if (!isValid || dirtySlices[y] != 0) {
      var cursor = 0;
      final yOff = y << 10;
      final rowBase = y << 5;
      final posY = y << 5;
      for (var z = 0; z < maxZ; z++) {
        var bits = rowOcc[rowBase | z] & xMask;
        if (bits == 0) continue;
        final rowOff = yOff | (z << 5);
        final posYZ = posY | (z << 10);
        while (bits != 0) {
          final x = ctz32(bits);
          bits &= bits - 1;
          final color = source[rowOff | x];
          final outColor = hasRenderColors ? (renderColors[color] ?? color) : color;
          sliceBuf[cursor] = (posYZ | x | VoxelMeshRecord.unitRoundedXYBits).toUnsigned(32);
          sliceBuf[cursor + 1] = ((outColor & 0xFFFFFF) | VoxelMeshRecord.unitRoundedZBits).toUnsigned(32);
          cursor += 2;
        }
      }
      slices[y] = cursor == 0 ? _RegionMeshCache._emptySlice : sliceBuf.sublist(0, cursor);
      cache.rebuiltSlices++;
    }
    totalWords += slices[y].length;
  }

  if (totalWords == 0) return const [];
  final result = Uint32List(totalWords);
  var offset = 0;
  for (var y = 0; y < maxY; y++) {
    final slice = slices[y];
    final len = slice.length;
    if (len != 0) {
      result.setRange(offset, offset + len, slice);
      offset += len;
    }
  }
  return [VoxelMeshPart(result, kind: VoxelMeshKind.roundedCubes)];
}
