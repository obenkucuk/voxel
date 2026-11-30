import 'dart:collection';
import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/spatial.dart';

final class _TestQuery implements VoxelQuery {
  _TestQuery(this.table);

  @override
  final VoxelBlockTable table;
  final Map<IVec3, int> cells = HashMap();

  @override
  int getBlockXYZ(int x, int y, int z) => y < 0 ? 1 : (cells[IVec3(x, y, z)] ?? 0);

  void setBlock(IVec3 cell, int id) {
    if (cell.y < 0) return;
    if (id == 0) {
      cells.remove(cell);
    } else {
      cells[cell] = id;
    }
  }
}

void main() {
  final table = VoxelBlockTable([
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0), // 0 air
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
    const VoxelBlockDef(shape: VoxelShapeKind.slab, solid: true, opaque: false, r: 0.6, g: 0.5, b: 0.4), // 2 slab
  ]);

  test('VoxelRaycast, Reach, selectionBoxAt, VoxelBoxModel, and angles work together', () {
    final world = _TestQuery(table);
    world.setBlock(const IVec3(4, 1, 0), 2); // slab
    final hit = VoxelRaycast.solid(world, Vector3(0.5, 1.2, 0.5), Vector3(1, 0, 0), 10);
    expect(hit?.block, const IVec3(4, 1, 0));
    expect(Reach.toBarrier(world, Vector3(0.5, 1.2, 0.5), Vector3(1, 0, 0), 10), closeTo(3.5, 1e-6));
    expect(selectionBoxAt(world, 4, 1, 0), const CollisionBox(4, 1, 0, 5, 1.5, 1));

    final vox = <IVec3, Vector3>{};
    VoxelBoxModel.box(vox, IVec3.zero, const IVec3(1, 0, 0), Vector3(1, 0, 0));
    final arrays = VoxelBoxModel.arrays(vox, 0.5);
    expect(arrays!.faces, 10); // 2 adjacent cubes share 2 faces -> 12 - 2 = 10

    final q = eulerYXZ(0.2, -0.5, 0.1);
    expect(q.length, closeTo(1.0, 1e-6));
    expect(lerpAngle(0, 3 * math.pi / 2, 0.5), closeTo(-math.pi / 4, 1e-6));
  });
}
