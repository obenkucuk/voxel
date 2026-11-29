import 'dart:typed_data';

/// Whether a rounded coarse cell lies inside a complete opaque backing shell.
///
/// [blocks] is the rounded backing's replicated 32³ occupancy with a one-cell
/// halo (X/Z/Y order). All 26 neighbors are required: face neighbors alone leave
/// diagonal seam channels. The halo represents an entire adjacent coarse cell,
/// so coarse coordinates beyond the region are clamped to that halo. The
/// backing loader must already have clipped occupancy to physical board bounds.
/// Call only when opaque seam backing is enabled; its geometry remains present.
bool roundedCellEnclosed(Uint32List blocks, int x, int y, int z, int step) {
  const size = 32, stride = size + 2;
  // We only have enough halo to prove enclosure for region-owned cells.
  if (x < 0 || y < 0 || z < 0 || x >= size || y >= size || z >= size) {
    return false;
  }
  for (var dy = -step; dy <= step; dy += step) {
    final iy = (y + dy).clamp(-1, size) + 1;
    for (var dz = -step; dz <= step; dz += step) {
      final iz = (z + dz).clamp(-1, size) + 1;
      final row = iy * stride * stride + iz * stride;
      for (var dx = -step; dx <= step; dx += step) {
        final ix = (x + dx).clamp(-1, size) + 1;
        if (blocks[row + ix] == 0) return false;
      }
    }
  }
  return true;
}
