import 'dart:collection';
import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/voxel_engine.dart';

final class _TestEditor implements VoxelEditor {
  _TestEditor(this.table);

  @override
  final VoxelBlockTable table;
  final Map<IVec3, int> cells = HashMap();

  @override
  int getBlockXYZ(int x, int y, int z) => y < 0 ? 1 : (cells[IVec3(x, y, z)] ?? 0);

  @override
  bool setBlock(IVec3 cell, int id) {
    if (cell.y < 0) return false;
    final old = getBlockXYZ(cell.x, cell.y, cell.z);
    if (old == id) return false;
    if (id == 0) {
      cells.remove(cell);
    } else {
      cells[cell] = id;
    }
    return true;
  }
}

void main() {
  final table = VoxelBlockTable([
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0), // 0 air
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
    const VoxelBlockDef(
      shape: VoxelShapeKind.liquid,
      solid: false,
      opaque: false,
      r: 0.1,
      g: 0.4,
      b: 0.9,
      a: 0.6,
      liquidKind: 0,
      liquidSource: true,
    ), // 2 water source
    const VoxelBlockDef(
      shape: VoxelShapeKind.liquid,
      solid: false,
      opaque: false,
      r: 0.2,
      g: 0.5,
      b: 0.9,
      a: 0.6,
      liquidKind: 0,
      liquidSource: false,
    ), // 3 water flow
    const VoxelBlockDef(shape: VoxelShapeKind.slab, solid: true, opaque: false, r: 0.6, g: 0.5, b: 0.4), // 4 slab
    const VoxelBlockDef(shape: VoxelShapeKind.fence, solid: true, opaque: false, r: 0.5, g: 0.3, b: 0.1), // 5 fence
  ]);

  test('LiquidFlow spreads from source across solid floor and drains when source removed', () {
    final world = _TestEditor(table);
    for (var x = -5; x <= 5; x++) {
      for (var z = -5; z <= 5; z++) {
        world.setBlock(IVec3(x, 0, z), 1);
      }
    }
    final flow = LiquidFlow(
      table: table,
      rules: const [LiquidRule(flowingId: 3, period: 0.1, reach: 3)],
      canEnter: (id) => id == 0,
    );

    void setCell(IVec3 c, int id) {
      final old = world.getBlockXYZ(c.x, c.y, c.z);
      if (world.setBlock(c, id)) flow.touch(world, c, old, id);
    }

    setCell(const IVec3(0, 1, 0), 2);
    for (var i = 0; i < 6; i++) {
      // Simulate world wiring where LiquidFlow writes also trigger touch.
      final snapshot = Map<IVec3, int>.from(world.cells);
      flow.tick(world, 0.1);
      for (final e in world.cells.entries) {
        if (snapshot[e.key] != e.value) flow.touch(world, e.key, snapshot[e.key] ?? 0, e.value);
      }
    }
    expect(world.getBlockXYZ(3, 1, 0), 3);
    expect(world.getBlockXYZ(4, 1, 0), 0); // beyond reach = 3

    // Removing source drains the sideways flow.
    setCell(const IVec3(0, 1, 0), 0);
    for (var i = 0; i < 10; i++) {
      final snapshot = Map<IVec3, int>.from(world.cells);
      flow.tick(world, 0.1);
      for (final e in snapshot.entries) {
        final cur = world.getBlockXYZ(e.key.x, e.key.y, e.key.z);
        if (cur != e.value) flow.touch(world, e.key, e.value, cur);
      }
    }
    expect(world.getBlockXYZ(3, 1, 0), 0);
  });

  test('Pathfinder detours around fences and steps onto 1-high ledges', () {
    final world = _TestEditor(table);
    for (var x = -2; x <= 6; x++) {
      for (var z = -2; z <= 2; z++) {
        world.setBlock(IVec3(x, 0, z), 1);
      }
    }
    // Fence wall at x = 2, z = -1..1 (opening at z = 2).
    world.setBlock(const IVec3(2, 1, -1), 5);
    world.setBlock(const IVec3(2, 1, 0), 5);
    world.setBlock(const IVec3(2, 1, 1), 5);

    final path = Pathfinder.find(world, const IVec3(0, 1, 0), const IVec3(4, 1, 0));
    expect(path, isNotEmpty);
    expect(path.last.x, closeTo(4.5, 1e-6));
    expect(path.last.z, closeTo(0.5, 1e-6));
    // Must not stand on any fence cell.
    for (final step in path) {
      expect(world.getBlockXYZ(step.x.floor(), step.y.floor() - 1, step.z.floor()), isNot(5));
    }
  });

  test('VoxelRaycast, Reach, selectionBoxAt, VoxelBoxModel, and angles work together', () {
    final world = _TestEditor(table);
    world.setBlock(const IVec3(4, 1, 0), 4); // slab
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
