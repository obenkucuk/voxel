import 'voxel_mesh_types.dart' show voxelRegionSize;
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';

/// Separates conservative region membership from a mesh's actual input halo.
/// New/removed regions still use [regions]; existing meshes can use [affects].
final class VoxelMeshInvalidation {
  /// Computes the set of mesh regions and optional precise cell list affected
  /// by [change] in [model].
  VoxelMeshInvalidation(VoxelModel model, VoxelChange change)
    : _cells = _preciseCells(model, change),
      regions = {
        for (final chunk in change.chunks)
          for (var y = (chunk.y * 16 - 1) ~/ voxelRegionSize; y <= (chunk.y * 16 + 16) ~/ voxelRegionSize; y++)
            for (var z = (chunk.z * 16 - 1) ~/ voxelRegionSize; z <= (chunk.z * 16 + 16) ~/ voxelRegionSize; z++)
              for (var x = (chunk.x * 16 - 1) ~/ voxelRegionSize; x <= (chunk.x * 16 + 16) ~/ voxelRegionSize; x++)
                (x: x, y: y, z: z),
      };

  /// Conservative set of region keys overlapping the dirty chunks and their
  /// 1-cell border halo.
  final Set<ChunkKey> regions;
  final List<VoxelCell>? _cells;

  static List<VoxelCell>? _preciseCells(VoxelModel model, VoxelChange change) {
    final cells = change.cells;
    if (change.reset ||
        change.resized ||
        cells == null ||
        cells.isEmpty ||
        cells.length > VoxelChange.maxTrackedCells) {
      return null;
    }
    final represented = <ChunkKey>{};
    for (final cell in cells) {
      final chunk = VoxelModel.chunkOf(cell.x, cell.y, cell.z);
      if (!model.contains(cell.x, cell.y, cell.z) || !change.chunks.contains(chunk)) {
        return null;
      }
      represented.add(chunk);
    }
    if (represented.length != change.chunks.length) return null;
    return List.unmodifiable(cells);
  }

  /// Rounded samples read whole LOD cells in the halo.
  /// Sharp meshes only read a one-cell halo, including at coarse LOD.
  bool affects(ChunkKey region, {required int step, required bool rounded}) {
    final cells = _cells;
    if (cells == null) return true;
    final halo = rounded ? step.clamp(1, 16) : 1;
    final x = region.x * voxelRegionSize;
    final y = region.y * voxelRegionSize;
    final z = region.z * voxelRegionSize;
    for (final cell in cells) {
      if (cell.x >= x - halo &&
          cell.x < x + voxelRegionSize + halo &&
          cell.y >= y - halo &&
          cell.y < y + voxelRegionSize + halo &&
          cell.z >= z - halo &&
          cell.z < z + voxelRegionSize + halo) {
        return true;
      }
    }
    return false;
  }
}
