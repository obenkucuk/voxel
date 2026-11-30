import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/spatial.dart';

class _RayWorld implements VoxelQuery {
  _RayWorld(this.table);

  final Map<IVec3, int> cells = {};

  @override
  final VoxelBlockTable table;

  @override
  int getBlockXYZ(int x, int y, int z) => cells[IVec3(x, y, z)] ?? VoxelBlockTable.air;
}

void main() {
  const stone = 1;
  const water = 2;
  const slab = 3;

  VoxelBlockTable makeTable() => VoxelBlockTable([
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0, g: 0, b: 0), // 0 air
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
    const VoxelBlockDef(
      shape: BlockShape.liquid,
      solid: false,
      opaque: false,
      r: 0,
      g: 0.3,
      b: 0.9,
      a: 0.6,
      liquidKind: 0,
    ), // 2 water
    const VoxelBlockDef(shape: BlockShape.slab, solid: true, opaque: false, r: 0.6, g: 0.6, b: 0.6), // 3 slab
  ]);

  group('VoxelRaycast', () {
    test('reports exact hit cell, distance, and face normal along all 6 cardinal directions', () {
      final world = _RayWorld(makeTable());
      world.cells[const IVec3(0, 0, 0)] = stone;

      final cases = <(Vector3, Vector3, IVec3)>[
        (Vector3(-2.5, 0.5, 0.5), Vector3(1, 0, 0), IVec3.left),
        (Vector3(3.5, 0.5, 0.5), Vector3(-1, 0, 0), IVec3.right),
        (Vector3(0.5, -2.5, 0.5), Vector3(0, 1, 0), IVec3.down),
        (Vector3(0.5, 3.5, 0.5), Vector3(0, -1, 0), IVec3.up),
        (Vector3(0.5, 0.5, -2.5), Vector3(0, 0, 1), IVec3.forward),
        (Vector3(0.5, 0.5, 3.5), Vector3(0, 0, -1), IVec3.back),
      ];

      for (final (origin, dir, expectedNormal) in cases) {
        final hit = VoxelRaycast.solid(world, origin, dir, 10.0);
        expect(hit, isNotNull);
        expect(hit!.block, const IVec3(0, 0, 0));
        expect(hit.normal, expectedNormal);
        expect(hit.distance, closeTo(2.5, 1e-6));
      }
    });

    test('solid skips liquid, liquid stops at solid wall, and degenerate rays do not hang', () {
      final world = _RayWorld(makeTable());
      world.cells[const IVec3(2, 0, 0)] = water;
      world.cells[const IVec3(4, 0, 0)] = stone;

      // Solid ray passes through water at x=2 and hits stone at x=4
      final solidHit = VoxelRaycast.solid(world, Vector3(0.5, 0.5, 0.5), Vector3(1, 0, 0), 10.0);
      expect(solidHit?.block, const IVec3(4, 0, 0));

      // Liquid ray hits water at x=2
      final liquidHit = VoxelRaycast.liquid(world, Vector3(0.5, 0.5, 0.5), Vector3(1, 0, 0), 10.0);
      expect(liquidHit, const IVec3(2, 0, 0));

      // From the other side, stone at x=4 blocks liquid ray before water at x=2
      final blockedLiquid = VoxelRaycast.liquid(world, Vector3(6.5, 0.5, 0.5), Vector3(-1, 0, 0), 10.0);
      expect(blockedLiquid, isNull);

      // Origin inside solid block returns distance 0 and zero normal
      final inside = VoxelRaycast.solid(world, Vector3(4.5, 0.5, 0.5), Vector3(1, 0, 0), 5.0);
      expect(inside?.block, const IVec3(4, 0, 0));
      expect(inside?.normal, IVec3.zero);
      expect(inside?.distance, 0.0);

      // Zero direction and negative reach terminate immediately without hanging
      expect(VoxelRaycast.solid(world, Vector3(0.5, 0.5, 0.5), Vector3.zero(), 5.0), isNull);
      expect(VoxelRaycast.solid(world, Vector3(0.5, 0.5, 0.5), Vector3(1, 0, 0), -1.0), isNull);
    });

    test('barrier respects partial slab height and does not produce NaN false hits on axis-aligned face planes', () {
      final world = _RayWorld(makeTable());
      world.cells[const IVec3(2, 0, 0)] = slab; // y in 0..0.5

      // Ray at y=0.25 hits the slab at x=2 (distance 1.5 from x=0.5)
      expect(VoxelRaycast.barrier(world, Vector3(0.5, 0.25, 0.5), Vector3(1, 0, 0), 5.0), closeTo(1.5, 1e-6));

      // Ray at y=0.75 passes cleanly over the slab
      expect(VoxelRaycast.barrier(world, Vector3(0.5, 0.75, 0.5), Vector3(1, 0, 0), 5.0), isNull);

      // Adversarial: ray parallel to Y (dy=0) lying exactly on slab's minZ=0 plane, but at y=0.75 (above slab!)
      // Must NOT falsely hit the slab due to 0 * infinity = NaN in slab test.
      expect(VoxelRaycast.barrier(world, Vector3(0.5, 0.75, 0.0), Vector3(1, 0, 0), 5.0), isNull);
    });
  });

  group('Reach', () {
    test('nearestBody respects wall occlusion (blockedAt), maxDist, inflate, and accepts filter', () {
      final world = _RayWorld(makeTable());
      world.cells[const IVec3(5, 0, 0)] = stone;

      final origin = Vector3(0.5, 0.5, 0.5);
      final dir = Vector3(1, 0, 0);
      final wallDist = Reach.toBlock(world, origin, dir, 10.0);
      expect(wallDist, closeTo(4.5, 1e-6));

      final nearBody = VoxelBody()
        ..position = Vector3(3.0, 0.0, 0.5)
        ..halfWidth = 0.4
        ..height = 1.0;
      final behindWall = VoxelBody()
        ..position = Vector3(7.0, 0.0, 0.5)
        ..halfWidth = 0.4
        ..height = 1.0;
      final offAxis = VoxelBody()
        ..position = Vector3(2.0, 0.0, 1.0)
        ..halfWidth = 0.3
        ..height = 1.0;

      // behindWall is occluded by stone at x=5
      expect(Reach.nearestBody([behindWall], origin, dir, maxDist: 10.0, blockedAt: wallDist), isNull);
      // nearBody is in front of wall
      expect(
        Reach.nearestBody([behindWall, nearBody], origin, dir, maxDist: 10.0, blockedAt: wallDist),
        same(nearBody),
      );
      // accepts filter skips nearBody
      expect(
        Reach.nearestBody([nearBody], origin, dir, maxDist: 10.0, blockedAt: wallDist, accepts: (_) => false),
        isNull,
      );
      // offAxis misses without inflate, hits with inflate=0.3
      expect(Reach.nearestBody([offAxis], origin, dir, maxDist: 10.0), isNull);
      expect(Reach.nearestBody([offAxis], origin, dir, maxDist: 10.0, inflate: 0.3), same(offAxis));
    });
  });
}
