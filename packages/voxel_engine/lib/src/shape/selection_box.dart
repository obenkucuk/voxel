import 'dart:math' as math;

import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';
import 'block_collision.dart';

const double _panel = 0.1875;

/// Returns the world-space selection outline box matching the visible geometry
/// at `([x], [y], [z])`.
CollisionBox selectionBoxAt(VoxelQuery q, int x, int y, int z) {
  final table = q.table;
  final id = q.getBlockXYZ(x, y, z);
  final shape = table.shapeOf(id);
  bool opaqueAt(int dx, int dz) => table.isOpaque(q.getBlockXYZ(x + dx, y, z + dz));
  final lx = x & 15;
  final lz = z & 15;
  final local = switch (shape) {
    VoxelShapeKind.cross => _plant(lx, y, lz, 0.28, 0.55 + ((lx + lz) % 3) * 0.1),
    VoxelShapeKind.flower => _plant(lx, y, lz, 0.14, 0.62),
    VoxelShapeKind.torch => const CollisionBox(0.4, 0, 0.4, 0.6, 0.62, 0.6),
    VoxelShapeKind.wallTorch =>
      opaqueAt(-1, 0)
          ? const CollisionBox(0.0, 0.3, 0.4, 0.2, 0.85, 0.6)
          : opaqueAt(1, 0)
          ? const CollisionBox(0.8, 0.3, 0.4, 1.0, 0.85, 0.6)
          : opaqueAt(0, -1)
          ? const CollisionBox(0.4, 0.3, 0.0, 0.6, 0.85, 0.2)
          : const CollisionBox(0.4, 0.3, 0.8, 0.6, 0.85, 1.0),
    VoxelShapeKind.panelZ => const CollisionBox(0, 0, 0, 1, 1, _panel),
    VoxelShapeKind.panelX => const CollisionBox(0, 0, 0, _panel, 1, 1),
    VoxelShapeKind.slab => const CollisionBox(0, 0, 0, 1, 0.5, 1),
    VoxelShapeKind.wire ||
    VoxelShapeKind.railNs ||
    VoxelShapeKind.railEw ||
    VoxelShapeKind.railNe ||
    VoxelShapeKind.railNw ||
    VoxelShapeKind.railSe ||
    VoxelShapeKind.railSw => const CollisionBox(0, 0, 0, 1, 0.125, 1),
    VoxelShapeKind.railSlopeN ||
    VoxelShapeKind.railSlopeE ||
    VoxelShapeKind.railSlopeS ||
    VoxelShapeKind.railSlopeW => const CollisionBox(0, 0, 0, 1, 0.875, 1),
    VoxelShapeKind.fence => _fence(q, x, y, z),
    VoxelShapeKind.ladder => ladderBoxAt(q, x, y, z),
    VoxelShapeKind.custom => _boundingSubBox(table.renderShapeOf(id).subBoxes),
    VoxelShapeKind.cube ||
    VoxelShapeKind.liquid ||
    VoxelShapeKind.stairsN ||
    VoxelShapeKind.stairsE ||
    VoxelShapeKind.stairsS ||
    VoxelShapeKind.stairsW => CollisionBox.full,
  };
  return local.shifted(x, y, z);
}

CollisionBox _boundingSubBox(List<SubBox16> boxes) {
  if (boxes.isEmpty) return CollisionBox.full;
  var x0 = boxes[0].x0;
  var y0 = boxes[0].y0;
  var z0 = boxes[0].z0;
  var x1 = boxes[0].x1;
  var y1 = boxes[0].y1;
  var z1 = boxes[0].z1;
  for (var i = 1; i < boxes.length; i++) {
    final b = boxes[i];
    x0 = math.min(x0, b.x0);
    y0 = math.min(y0, b.y0);
    z0 = math.min(z0, b.z0);
    x1 = math.max(x1, b.x1);
    y1 = math.max(y1, b.y1);
    z1 = math.max(z1, b.z1);
  }
  return CollisionBox(x0, y0, z0, x1, y1, z1);
}

CollisionBox _plant(int lx, int y, int lz, double half, double top) {
  final cx = 0.5 + ((lx * 7 + lz * 13 + y) % 5) * 0.06 - 0.12;
  final cz = 0.5 + ((lx * 3 + lz * 11) % 5) * 0.06 - 0.12;
  return CollisionBox(cx - half, 0, cz - half, cx + half, top, cz + half);
}

CollisionBox _fence(VoxelQuery q, int x, int y, int z) {
  const p0 = 0.375;
  const p1 = 0.625;
  final joins = fenceJoinsAt(q, x, y, z);
  return CollisionBox(
    joins & FenceJoin.west != 0 ? 0 : p0,
    0,
    joins & FenceJoin.north != 0 ? 0 : p0,
    joins & FenceJoin.east != 0 ? 1 : p1,
    1,
    joins & FenceJoin.south != 0 ? 1 : p1,
  );
}
