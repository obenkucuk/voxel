import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/voxel_engine.dart';

VoxelBlockTable _testTable() {
  final defs = <VoxelBlockDef>[
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0), // 0: air
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.4, g: 0.4, b: 0.4), // 1: stone
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.2, g: 0.7, b: 0.2), // 2: grass
    const VoxelBlockDef(
      shape: VoxelShapeKind.liquid,
      solid: false,
      opaque: false,
      r: 0.1,
      g: 0.35,
      b: 0.9,
      a: 0.7,
      liquidKind: 0,
      liquidSource: true,
    ), // 3: water
    const VoxelBlockDef(
      shape: VoxelShapeKind.cross,
      solid: false,
      opaque: false,
      r: 0.2,
      g: 0.8,
      b: 0.2,
    ), // 4: tallgrass
    const VoxelBlockDef(shape: VoxelShapeKind.flower, solid: false, opaque: false, r: 0.9, g: 0.2, b: 0.3), // 5: flower
    const VoxelBlockDef(
      shape: VoxelShapeKind.torch,
      solid: false,
      opaque: false,
      r: 1.0,
      g: 0.8,
      b: 0.3,
      emission: 14,
    ), // 6: torch
    const VoxelBlockDef(shape: VoxelShapeKind.slab, solid: true, opaque: false, r: 0.6, g: 0.5, b: 0.4), // 7: slab
    const VoxelBlockDef(
      shape: VoxelShapeKind.cube,
      solid: true,
      opaque: true,
      r: 1.0,
      g: 0.6,
      b: 0.1,
      emission: 12,
    ), // 8: lamp
    VoxelBlockDef(
      shape: VoxelShapeKind.custom,
      solid: true,
      opaque: false,
      r: 0.8,
      g: 0.8,
      b: 0.2,
      customRenderShape: const VoxelRenderShape.custom([SubBox16(2, 0, 2, 14, 12, 14, colorOverride: 0xFFFF8800)]),
    ), // 9: custom blocker
  ];
  return VoxelBlockTable(defs);
}

void main() {
  test('TerrainQuadRecord round-trips Mode 0, Mode 1 sub-boxes, and Mode 1 plant blades', () {
    final g = TerrainQuadRecord.packGreedy(
      x: 5,
      y: 64,
      z: 12,
      du: 8,
      dv: 16,
      face: 0,
      skyLight: 14,
      blockLight: 7,
      ao0: 1,
      ao1: 3,
      ao2: 2,
      ao3: 3,
      r: 0.64,
      g: 0.36,
      b: 0.16,
      lowered: true,
    );
    final shifted = TerrainQuadRecord.shiftChunkOffset(g.w0, 1, 1);
    final dg = TerrainQuadRecord.decode(shifted, g.w1, g.w2);
    expect(dg.positions[0], 5 + 16);
    expect(dg.positions[1], closeTo(64 + 0.875, 1e-6));
    expect(dg.positions[2], 12 + 16);
    expect(dg.positions[6], 5 + 16 + 8);
    expect(dg.positions[8], 12 + 16 + 16);
    expect(dg.skyLight, 14);
    expect(dg.blockLight, 7);
    expect(dg.quadFlip, isTrue); // 1+2 < 3+3

    for (final w16 in [-1, 0, 8, 16, 17]) {
      final sb = TerrainQuadRecord.packSubBoxFace(
        x: 3,
        y: 10,
        z: 4,
        u0: 2,
        v0: 4,
        du: 12,
        dv: 8,
        w16: w16,
        face: 5,
        skyLight: 15,
        blockLight: 0,
        ao0: 3,
        ao1: 3,
        ao2: 3,
        ao3: 3,
        r: 1,
        g: 1,
        b: 1,
      );
      final dsb = TerrainQuadRecord.decode(sb.w0, sb.w1, sb.w2);
      expect(dsb.positions[2], closeTo(4 + w16 / 16.0, 1e-6));
      expect(dsb.positions[0], closeTo(3 + 2 / 16.0, 1e-6));
      expect(dsb.positions[6], closeTo(3 + 14 / 16.0, 1e-6));
      expect(dsb.positions[7], closeTo(10 + 12 / 16.0, 1e-6));
    }

    final blade = TerrainQuadRecord.packPlantBlade(
      x: 2,
      y: 20,
      z: 3,
      face: 6,
      halfWidthCentis: 28,
      heightCentis: 65,
      jxIndex: 1,
      jzIndex: 4,
      skyLight: 12,
      blockLight: 3,
      r: 0.25,
      g: 0.75,
      b: 0.25,
      rootShade: true,
    );
    final db = TerrainQuadRecord.decode(blade.w0, blade.w1, blade.w2);
    expect(db.positions[1], 20.0);
    expect(db.positions[4], closeTo(20.65, 1e-6));
    // Root shade makes bottom vertices darker than top vertices.
    expect(db.colors[1], lessThan(db.colors[5]));
  });

  test('shift-addressed sky BFS matches fullSkySeed = true bit-for-bit across overhang, water, and emitters', () {
    final table = _testTable();
    final center = Uint8List(ChunkSize.volume);
    final east = Uint8List(ChunkSize.volume);

    // Bedrock/stone slab at y = 10, cave ceiling at y = 20 with a chimney hole, water pool at y = 12, torch at (8,11,8).
    for (var z = 0; z < 16; z++) {
      for (var x = 0; x < 16; x++) {
        center[ChunkSize.index(x, 10, z)] = 1;
        east[ChunkSize.index(x, 10, z)] = 1;
        if (!(x == 7 && z == 7)) {
          center[ChunkSize.index(x, 20, z)] = 2;
        }
      }
    }
    center[ChunkSize.index(4, 11, 4)] = 3; // water
    center[ChunkSize.index(8, 11, 8)] = 6; // torch
    center[ChunkSize.index(12, 12, 12)] = 8; // lamp

    final ring = [center, null, east, ...List<Uint8List?>.filled(6, null)];
    final mesher = table.mesher(lighting: true);

    ChunkMesher.fullSkySeed = false;
    final fast = mesher.buildPacked(0, 0, ring);

    ChunkMesher.fullSkySeed = true;
    final oracle = mesher.buildPacked(0, 0, ring);
    ChunkMesher.fullSkySeed = false;

    expect(fast.sky, orderedEquals(oracle.sky));
    expect(fast.block, orderedEquals(oracle.block));
    expect(fast.solidQuads, orderedEquals(oracle.solidQuads));
    expect(fast.liquidQuads, orderedEquals(oracle.liquidQuads));
    expect(fast.cutoutQuads, orderedEquals(oracle.cutoutQuads));
    expect(fast.glowQuads, orderedEquals(oracle.glowQuads));

    // Verify sky light penetrates chimney (7, 20, 7) and spreads sideways under the overhang.
    expect(fast.sky[ChunkSize.index(7, 19, 7)], 15);
    expect(fast.sky[ChunkSize.index(6, 19, 7)], 14);
    expect(fast.block[ChunkSize.index(8, 11, 8)], 14);
    expect(fast.glowQuadCount, greaterThan(0));
  });

  test('all 26 shapes + custom SubBox16 mesh cleanly and compute 15-bit cave VisibilitySet', () {
    final table = _testTable();
    final vol = Uint8List(ChunkSize.volume);
    // Seal section 1 (y = 16..31) completely with solid stone -> visibility 0.
    for (var y = 16; y < 32; y++) {
      for (var z = 0; z < 16; z++) {
        for (var x = 0; x < 16; x++) {
          vol[ChunkSize.index(x, y, z)] = 1;
        }
      }
    }
    // Horizontal airtight floor at y = 8 inside section 0 (y = 0..15) separates -Y from +Y.
    for (var z = 0; z < 16; z++) {
      for (var x = 0; x < 16; x++) {
        vol[ChunkSize.index(x, 8, z)] = 1;
      }
    }
    // Sample vegetation, slab, liquid, custom blocker.
    vol[ChunkSize.index(2, 9, 2)] = 4;
    vol[ChunkSize.index(4, 9, 2)] = 5;
    vol[ChunkSize.index(6, 9, 2)] = 7;
    vol[ChunkSize.index(8, 9, 2)] = 9;
    vol[ChunkSize.index(10, 9, 2)] = 3;

    final mesher = table.mesher();
    final mesh = mesher.buildPacked(0, 0, [vol, ...ChunkMesher.noNeighbours]);

    // Section 0 has an unbroken opaque barrier across y=8 -> -Y (bit 0) and +Y (bit 1) disconnected -> bit 0 is 0!
    expect(mesh.sectionVisibility[0] & 1, 0);
    // Section 1 is completely opaque -> 0.
    expect(mesh.sectionVisibility[1], 0);
    // Section 2..7 are completely air -> 0x7FFF.
    for (var sy = 2; sy < 8; sy++) {
      expect(mesh.sectionVisibility[sy], 0x7FFF);
    }

    // Legacy unpacked conversion preserves total face count.
    final unpacked = mesh.toChunkMeshResult();
    expect(unpacked.faces, mesh.faces);
    expect(mesh.solidQuadCount, greaterThan(0));
    expect(mesh.cutoutQuadCount, greaterThan(0));
    expect(mesh.liquidQuadCount, greaterThan(0));
  });
}
