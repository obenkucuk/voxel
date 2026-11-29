part of 'voxel_mesher.dart';

/// Rounded facades expose grooves between otherwise buried cells. Emit boxes
/// in bounded region batches. Their separate inset backing closes supported
/// seam channels without extending the facade boxes.
List<VoxelMeshPart> _meshRoundedRegion(VoxelMeshJob job, _CompositeScratch scratch, {_RegionMeshCache? cache}) {
  final cubes = _MeshWriter(job.renderColors, kind: VoxelMeshKind.roundedCubes);
  // Snapshot neighborhoods have a 16-cell halo. Larger rounded samples
  // would miss neighbor occupancy beyond that halo.
  final step = job.step.clamp(1, 16);
  final ox = job.region.x * voxelRegionSize;
  final oy = job.region.y * voxelRegionSize;
  final oz = job.region.z * voxelRegionSize;
  final slices = cache?.roundedSlices;
  final dirtySlices = cache?.dirtyRoundedSlices;
  final useSliceCache = cache != null && slices != null && dirtySlices != null && step == 1;
  if (!job.seamBackingEnabled) {
    scratch._expandedOwner = null;
    if (step == 1) {
      scratch.loadBlocksOnly(job);
    } else {
      scratch.loadRoundedBlocksOnly(job, step);
    }
  }
  const b = _CompositeScratch.b;
  const sliceStride = b * b;
  final blocks = scratch._blocks;

  for (var y = 0; y < voxelRegionSize && oy + y < job.height; y += step) {
    if (useSliceCache && cache.valid && dirtySlices[y] == 0) {
      cubes.append(slices[y]);
      continue;
    }
    final sliceWriter = useSliceCache
        ? _MeshWriter(job.renderColors, kind: VoxelMeshKind.roundedCubes, initialCapacity: 32)
        : cubes;
    final yOff = (y + 1) * sliceStride;
    for (var z = 0; z < voxelRegionSize && oz + z < job.depth; z += step) {
      final rowOff = yOff + (z + 1) * b + 1;
      for (var x = 0; x < voxelRegionSize && ox + x < job.width; x += step) {
        final index = rowOff + x;
        final color = blocks[index];
        if (color == 0) continue;
        final sx = (job.width - ox - x).clamp(1, step);
        final sy = (job.height - oy - y).clamp(1, step);
        final sz = (job.depth - oz - z).clamp(1, step);
        final position = x | (y << 5) | (z << 10);
        final size = sx | (sy << 6) | (sz << 12);
        final enclosed = job.seamBackingEnabled && roundedCellEnclosed(blocks, x, y, z, step);
        if (!enclosed) {
          sliceWriter.record(position, size, (job.renderColors[color] ?? color) & 0xFFFFFF);
        }
      }
    }
    if (useSliceCache) {
      final parts = sliceWriter.finish();
      slices[y] = parts;
      cubes.append(parts);
    }
  }
  return cubes.finish();
}
