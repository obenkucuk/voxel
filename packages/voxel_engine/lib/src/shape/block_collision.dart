import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';

/// Bitmask of horizontal neighbours joined by a fence at a cell.
abstract final class FenceJoin {
  /// Toward `-x`.
  static const int west = 1;

  /// Toward `+x`.
  static const int east = 2;

  /// Toward `-z`.
  static const int north = 4;

  /// Toward `+z`.
  static const int south = 8;
}

/// Bitmask of neighbours joined by the fence at `([x], [y], [z])`.
///
/// Joins horizontal neighbours that are opaque or also a fence, matching the
/// mesher's rail rule so rendering, selection outlines, and physics never disagree.
int fenceJoinsAt(VoxelQuery q, int x, int y, int z) {
  final table = q.table;
  bool joins(int dx, int dz) {
    final n = q.getBlockXYZ(x + dx, y, z + dz);
    return n != VoxelBlockTable.air && (table.isOpaque(n) || table.shapeOf(n) == VoxelShapeKind.fence);
  }

  return (joins(-1, 0) ? FenceJoin.west : 0) |
      (joins(1, 0) ? FenceJoin.east : 0) |
      (joins(0, -1) ? FenceJoin.north : 0) |
      (joins(0, 1) ? FenceJoin.south : 0);
}

/// Animal fence barrier height (`1.5` cells tall so penned mobs cannot jump out).
const double fenceBarrierHeight = 1.5;

/// Collision boxes for a fence with [joins] in `0..1` cell space.
///
/// When [barrier] is `true`, boxes extend to [fenceBarrierHeight]. Returned
/// lists are immutable constants and must not be mutated.
List<CollisionBox> fenceBoxesOf(int joins, {bool barrier = false}) => (barrier ? _barrierBoxes : _fenceBoxes)[joins];

final List<List<CollisionBox>> _fenceBoxes = _fenceTable(CollisionBox.fencePost.y1);
final List<List<CollisionBox>> _barrierBoxes = _fenceTable(fenceBarrierHeight);

List<List<CollisionBox>> _fenceTable(double top) => List.unmodifiable([
  for (var joins = 0; joins < 16; joins++) List<CollisionBox>.unmodifiable(_buildFenceBoxes(joins, top)),
]);

List<CollisionBox> _buildFenceBoxes(int joins, double top) {
  const post = CollisionBox.fencePost;
  final alongX = joins & (FenceJoin.west | FenceJoin.east) != 0;
  final alongZ = joins & (FenceJoin.north | FenceJoin.south) != 0;
  if (!alongX && !alongZ) {
    return [CollisionBox(post.x0, post.y0, post.z0, post.x1, top, post.z1)];
  }
  return [
    if (alongX)
      CollisionBox(
        joins & FenceJoin.west != 0 ? 0 : post.x0,
        post.y0,
        post.z0,
        joins & FenceJoin.east != 0 ? 1 : post.x1,
        top,
        post.z1,
      ),
    if (alongZ)
      CollisionBox(
        post.x0,
        post.y0,
        joins & FenceJoin.north != 0 ? 0 : post.z0,
        post.x1,
        top,
        joins & FenceJoin.south != 0 ? 1 : post.z1,
      ),
  ];
}

/// Depth of ladder geometry against its host wall.
const double ladderDepth = VoxelShapeSpecs.ladderDepth;

/// Minimum horizontal rail coordinate of a ladder in `0..1` cell space.
const double ladderRail0 = VoxelShapeSpecs.ladderRailMin;

/// Maximum horizontal rail coordinate of a ladder in `0..1` cell space.
const double ladderRail1 = VoxelShapeSpecs.ladderRailMax;

/// Collision box for a ladder at `([x], [y], [z])` in `0..1` cell space,
/// resting on the first opaque horizontal neighbour (`-x`, `+x`, `+z`, else `-z`).
CollisionBox ladderBoxAt(VoxelQuery q, int x, int y, int z) {
  final table = q.table;
  bool opaqueAt(int dx, int dz) => table.isOpaque(q.getBlockXYZ(x + dx, y, z + dz));
  if (opaqueAt(-1, 0)) return const CollisionBox(0, 0, ladderRail0, ladderDepth, 1, ladderRail1);
  if (opaqueAt(1, 0)) return const CollisionBox(1 - ladderDepth, 0, ladderRail0, 1, 1, ladderRail1);
  if (opaqueAt(0, 1)) return const CollisionBox(ladderRail0, 0, 1 - ladderDepth, ladderRail1, 1, 1);
  return const CollisionBox(ladderRail0, 0, 0, ladderRail1, 1, ladderDepth);
}

/// Collision boxes at world cell `([x], [y], [z])` in `0..1` cell space,
/// resolving neighbour-dependent fences and ladders.
List<CollisionBox> collisionBoxesAt(VoxelQuery q, int x, int y, int z, {bool fenceBarrier = false}) {
  final table = q.table;
  final id = q.getBlockXYZ(x, y, z);
  final shape = table.shapeOf(id);
  if (shape == VoxelShapeKind.fence && table.isSolid(id)) {
    return fenceBoxesOf(fenceJoinsAt(q, x, y, z), barrier: fenceBarrier);
  }
  if (shape == VoxelShapeKind.ladder) return [ladderBoxAt(q, x, y, z)];
  return table.collisionBoxes(id);
}
