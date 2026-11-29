import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';

void main() {
  const airId = 0;
  const stoneId = 1;
  const slabId = 2;
  const fenceId = 3;
  const ladderId = 4;
  const waterId = 5;
  const customGateId = 6;

  final table = VoxelBlockTable([
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0),
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5),
    const VoxelBlockDef(shape: VoxelShapeKind.slab, solid: true, opaque: false, r: 0.6, g: 0.6, b: 0.6),
    const VoxelBlockDef(shape: VoxelShapeKind.fence, solid: true, opaque: false, r: 0.5, g: 0.3, b: 0.1),
    const VoxelBlockDef(shape: VoxelShapeKind.ladder, solid: true, opaque: false, r: 0.6, g: 0.4, b: 0.2),
    const VoxelBlockDef(
      shape: VoxelShapeKind.liquid,
      solid: false,
      opaque: false,
      r: 0.1,
      g: 0.4,
      b: 0.9,
      a: 0.6,
      liquidKind: 1,
      liquidSource: true,
    ),
    VoxelBlockDef(
      shape: VoxelShapeKind.custom,
      solid: true,
      opaque: false,
      r: 0.9,
      g: 0.7,
      b: 0.1,
      emission: 8,
      customRenderShape: const VoxelRenderShape.custom([
        SubBox16(0, 0, 6, 4, 16, 10),
        SubBox16(12, 0, 6, 16, 16, 10),
      ]),
    ),
  ]);

  test('VoxelBlockTable packs typed arrays and custom SubBox16 shapes', () {
    expect(table.count, 7);
    expect(table.srgb24[airId], 0);
    expect(table.srgb24[stoneId] >>> 24, 255);
    expect(table.opaque[stoneId], 1);
    expect(table.opaque[slabId], 0);
    expect(table.solid[stoneId], 1);
    expect(table.solid[waterId], 0);
    expect(table.emission[customGateId], 8);
    expect(table.liquidKinds[stoneId], VoxelBlockDef.noLiquid);
    expect(table.liquidKinds[waterId], 1);

    final gateBoxes = table.collisionBoxes(customGateId);
    expect(gateBoxes.length, 2);
    expect(gateBoxes[0], const CollisionBox(0, 0, 0.375, 0.25, 1, 0.625));
    expect(gateBoxes[1], const CollisionBox(0.75, 0, 0.375, 1, 1, 0.625));
  });

  test('fenceJoinsAt, ladderBoxAt, and VoxelBody swept collision behave consistently', () {
    final grid = VoxelWorldGrid(ringSize: 8, sectionsY: 2);
    final query = VoxelWorldQuery(grid, table);

    // Build a stone floor at y = 0 from x = -4..8, z = -4..8
    for (var x = -4; x <= 8; x++) {
      for (var z = -4; z <= 8; z++) {
        grid.setCell(x, 0, z, stoneId);
      }
    }
    // Slab step at (3, 1, 0), fence at (5, 1, 0) joined to stone at (6, 1, 0),
    // ladder at (2, 1, 2) on west wall stone (1, 1, 2).
    grid.setCell(3, 1, 0, slabId);
    grid.setCell(5, 1, 0, fenceId);
    grid.setCell(6, 1, 0, stoneId);
    grid.setCell(1, 1, 2, stoneId);
    grid.setCell(2, 1, 2, ladderId);
    // 2-deep water pool at (0..1, 1..2, -2).
    grid.setCell(0, 1, -2, waterId);
    grid.setCell(0, 2, -2, waterId);

    expect(fenceJoinsAt(query, 5, 1, 0), FenceJoin.east);
    final fenceBarrierBoxes = collisionBoxesAt(query, 5, 1, 0, fenceBarrier: true);
    expect(fenceBarrierBoxes.single.y1, fenceBarrierHeight);
    expect(ladderBoxAt(query, 2, 1, 2), const CollisionBox(0, 0, ladderRail0, ladderDepth, 1, ladderRail1));

    final body = VoxelBody()
      ..setup(query, 0.3, 1.75)
      ..position = Vector3(2.3, 1.05, 0.5)
      ..velocity = Vector3(0, -2.0, 0);

    // Land on floor first, then walk into slab under gravity and request halfStep lift.
    body.move(0.1);
    expect(body.onFloor, isTrue);
    body.velocity = Vector3(4.0, -1.0, 0);
    body.move(0.2);
    expect(body.onFloor, isTrue);
    expect(body.hitWall, isTrue);
    expect(body.stepAhead(), VoxelBody.halfStep);

    // Standing gravity settles on floor y = 1.0 + skin.
    body.position = Vector3(0.5, 1.5, 0.5);
    body.velocity = Vector3(0, -10.0, 0);
    body.move(0.2);
    expect(body.onFloor, isTrue);
    expect(body.position.y, closeTo(1.0 + VoxelBody.skin, 1e-6));

    // Sensing deep liquid toggles headInLiquid and reduced liquidGravity.
    body.position = Vector3(0.5, 1.0, -1.5);
    body.velocity = Vector3.zero();
    body.move(0.016);
    expect(body.inLiquid, isTrue);
    expect(body.headInLiquid, isTrue);
    expect(body.feetLiquid, 1);
  });
}
