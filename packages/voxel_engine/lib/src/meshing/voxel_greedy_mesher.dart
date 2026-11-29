part of 'voxel_mesher.dart';

/// Bitmask for [count] consecutive bits (`1..32`) starting at [start] (`0..31`).
int _bitRange32(int start, int count) => count == 32 ? 0xffffffff : (((1 << count) - 1) << start).toUnsigned(32);

/// Direct 32³ single-32-bit-word binary greedy mesher for sharp regions.
/// Emits shader-compatible subcell coordinates at pitch 1.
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
