import 'dart:typed_data';

import 'package:voxel_engine/src/shape/voxel_rounded_occlusion.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

void main() {
  const stride = 34;
  int index(int x, int y, int z) => x + 1 + (z + 1) * stride + (y + 1) * stride * stride;

  for (final step in [1, 2, 4, 8, 16]) {
    test('reused rounded samples keep first-solid colors and halo at step $step', () {
      final depth = (step - 1).clamp(1, 16);
      final model = VoxelModel(width: 35, height: step + 1, depth: depth)
        // The second Y row comes later even though its X/Z coordinates are
        // smaller. At step one these coincide; the first-row write wins.
        ..setBlock(32 - step, step == 1 ? 0 : 1, 0, 0xFF223344)
        ..setBlock(31, 0, depth - 1, 0xFF112233)
        // This coarse sample begins outside the region and is physically
        // clipped to the board's final three X cells.
        ..setBlock(32 + (step - 1).clamp(0, 2), 0, depth - 1, 0xFF778899);
      final parts = meshVoxelRegion(
        VoxelMeshJob(
          region: (x: 0, y: 0, z: 0),
          chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
          width: model.width,
          height: model.height,
          depth: model.depth,
          step: step,
          rounded: true,
          renderColors: const {0xFF112233: 0xFFABCDEF},
        ),
      );
      final cubes = parts.singleWhere((p) => p.kind == VoxelMeshKind.roundedCubes);
      final position = 32 - step;
      final size = step | (step << 6) | (depth << 12);
      expect(cubes.records, [position.toDouble(), size.toDouble(), 0xABCDEF.toDouble()]);
    });
    test('enclosure requires all coarse supports at step $step', () {
      final blocks = Uint32List(stride * stride * stride)..fillRange(0, stride * stride * stride, 1);
      for (final cell in [0, 16, 32 - step]) {
        expect(roundedCellEnclosed(blocks, cell, cell, cell, step), isTrue);
        for (var dy = -step; dy <= step; dy += step) {
          for (var dz = -step; dz <= step; dz += step) {
            for (var dx = -step; dx <= step; dx += step) {
              final hole = index((cell + dx).clamp(-1, 32), (cell + dy).clamp(-1, 32), (cell + dz).clamp(-1, 32));
              blocks[hole] = 0;
              expect(roundedCellEnclosed(blocks, cell, cell, cell, step), isFalse);
              blocks[hole] = 1;
            }
          }
        }
      }
      expect(roundedCellEnclosed(blocks, 32, 0, 0, step), isFalse);
      expect(roundedCellEnclosed(blocks, -step, 0, 0, step), isFalse);
    });
  }
}
