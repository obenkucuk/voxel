import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';

/// All 256 occupancy neighborhoods, separated by air. Tiles straddle chunk
/// and region boundaries (31/32 and 63/64) and touch the board's thin axis.
/// Rotating the thin axis exercises each scratch stride and halo direction.
VoxelModel backingCapsAtlas(int thinAxis) {
  final dimensions = [65, 65, 65]..[thinAxis] = 2;
  final model = VoxelModel(width: dimensions[0], height: dimensions[1], depth: dimensions[2]);
  final u = (thinAxis + 1) % 3, v = (thinAxis + 2) % 3;
  for (var mask = 0; mask < 256; mask++) {
    for (var corner = 0; corner < 8; corner++) {
      if (mask & (1 << corner) == 0) continue;
      final cell = [0, 0, 0]
        ..[u] = 3 + (mask & 15) * 4
        ..[v] = 3 + (mask >> 4) * 4;
      for (var axis = 0; axis < 3; axis++) {
        cell[axis] += (corner >> axis) & 1;
      }
      model.setBlock(cell[0], cell[1], cell[2], corner.isEven ? 0xff123456 : 0xffabcdef);
    }
  }
  return model;
}

Iterable<VoxelMeshJob> backingCapsAtlasJobs(VoxelModel model, {required bool rounded, required int step}) sync* {
  for (var y = 0; y < model.height; y += voxelRegionSize) {
    for (var z = 0; z < model.depth; z += voxelRegionSize) {
      for (var x = 0; x < model.width; x += voxelRegionSize) {
        final region = (x: x ~/ 32, y: y ~/ 32, z: z ~/ 32);
        yield VoxelMeshJob(
          region: region,
          chunks: model.regionChunks(region, voxelRegionSize),
          width: model.width,
          height: model.height,
          depth: model.depth,
          step: step,
          rounded: rounded,
        );
      }
    }
  }
}
