import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/src/meshing/terrain_mesher_scratch.dart';

void main() {
  group('TerrainVisibilityBuilder', () {
    test('separates faces across an opaque dividing wall and connects through a carved tunnel', () {
      final scratch = TerrainMesherScratch.shared();
      final opaque = Uint8List(256);
      opaque[1] = 1;
      opaque[terrainSentinelId] = 1;

      // Clear section 0 (y=0..15) in the center chunk.
      for (var y = 0; y < 16; y++) {
        for (var z = 0; z < 16; z++) {
          final row = terrainCellIndex(0, y, z);
          scratch.blocks.fillRange(row, row + 16, 0);
        }
      }

      const builder = TerrainVisibilityBuilder();

      // 1. Solid opaque plane at x = 8 separates -X (face 2) from +X (face 3).
      for (var y = 0; y < 16; y++) {
        for (var z = 0; z < 16; z++) {
          scratch.blocks[terrainCellIndex(8, y, z)] = 1;
        }
      }
      final wallVis = builder.compute(scratch, opaque, topY: 15);
      final wallMask = SectionVisibilityMask(wallVis[0]);
      expect(wallMask.connects(2, 3), isFalse, reason: 'Solid x=8 wall must block -X to +X visibility');
      expect(wallMask.connects(0, 1), isTrue, reason: 'Both halves still connect -Y to +Y');
      // Sections above topY are empty -> all connected.
      expect(wallVis[1], SectionVisibilityMask.all.raw);

      // 2. Carve a 1x1 tunnel at (8, 7, 7) -> now -X connects to +X.
      scratch.blocks[terrainCellIndex(8, 7, 7)] = 0;
      final tunnelVis = builder.compute(scratch, opaque, topY: 15);
      expect(SectionVisibilityMask(tunnelVis[0]).connects(2, 3), isTrue);

      // 3. Completely solid section -> none connected.
      for (var y = 0; y < 16; y++) {
        for (var z = 0; z < 16; z++) {
          final row = terrainCellIndex(0, y, z);
          scratch.blocks.fillRange(row, row + 16, 1);
        }
      }
      final solidVis = builder.compute(scratch, opaque, topY: 15);
      expect(solidVis[0], SectionVisibilityMask.none.raw);
    });
  });

  group('TerrainLightSolver & ChunkMesher', () {
    test('surface-seeded sky BFS matches fullSkySeed on a roofed chamber with light shaft and torch', () {
      final table = VoxelBlockTable([
        const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0, g: 0, b: 0), // 0 air
        const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
        const VoxelBlockDef(shape: BlockShape.liquid, solid: false, opaque: false, r: 0, g: 0.3, b: 0.8, a: 0.6), // 2
        const VoxelBlockDef(
          shape: BlockShape.torch,
          solid: false,
          opaque: false,
          emission: 14,
          r: 1,
          g: 0.9,
          b: 0.4,
        ), // 3 torch
      ]);

      final center = Uint8List(ChunkSize.volume);
      // Floor at y=0, roof at y=10 with a 2x2 skylight hole at x=7..8, z=7..8
      for (var z = 0; z < ChunkSize.sizeZ; z++) {
        for (var x = 0; x < ChunkSize.sizeX; x++) {
          center[ChunkSize.index(x, 0, z)] = 1;
          final hole = x >= 7 && x <= 8 && z >= 7 && z <= 8;
          if (!hole) center[ChunkSize.index(x, 10, z)] = 1;
        }
      }
      // Water pool under the skylight hole and a torch in the dark corner
      center[ChunkSize.index(7, 5, 7)] = 2;
      center[ChunkSize.index(2, 1, 2)] = 3;

      final ring = <Uint8List?>[center, ...ChunkMesher.noNeighbours];
      final mesher = table.mesher(lighting: true);

      ChunkMesher.fullSkySeed = false;
      final fast = mesher.buildPacked(0, 0, ring);
      ChunkMesher.fullSkySeed = true;
      final full = mesher.buildPacked(0, 0, ring);
      ChunkMesher.fullSkySeed = false;

      expect(fast.sky, full.sky);
      expect(fast.block, full.block);
      // Torch at (2,1,2) emits 14 -> (3,1,2) must have 13.
      expect(fast.block[ChunkSize.index(2, 1, 2)], 14);
      expect(fast.block[ChunkSize.index(3, 1, 2)], 13);
      // Solid roof blocks skylight directly beneath.
      expect(fast.sky[ChunkSize.index(1, 9, 1)], lessThan(15));
      // Skylight hole lets full sky light down above water.
      expect(fast.sky[ChunkSize.index(7, 9, 7)], 15);
      // Water attenuates skylight by 2.
      expect(fast.sky[ChunkSize.index(7, 5, 7)], 13);
    });

    test('emits valid geometry for every built-in shape index and rejects malformed rings', () {
      final count = ChunkMesher.shapeIndices.length + 1;
      final palette = Float32List(count * 4);
      final shapes = Uint8List(count);
      final opaque = Uint8List(count);
      final emission = Uint8List(count);

      for (var i = 0; i < ChunkMesher.shapeIndices.length; i++) {
        final id = i + 1;
        final sh = ChunkMesher.shapeIndices[i];
        shapes[id] = sh;
        opaque[id] = sh == 0 ? 1 : 0;
        palette[id * 4] = 0.7;
        palette[id * 4 + 1] = 0.6;
        palette[id * 4 + 2] = 0.5;
        palette[id * 4 + 3] = sh == 2 ? 0.6 : 1.0;
      }

      final mesher = ChunkMesher(palette: palette, shape: shapes, opaque: opaque, emission: emission);
      expect(() => mesher.buildPacked(0, 0, const []), throwsArgumentError);
      expect(() => mesher.buildPacked(0, 0, List<Uint8List?>.filled(9, null)), throwsArgumentError);

      for (var i = 0; i < ChunkMesher.shapeIndices.length; i++) {
        final id = i + 1;
        final vol = Uint8List(ChunkSize.volume);
        vol[ChunkSize.index(8, 4, 8)] = id;
        final mesh = mesher.buildPacked(0, 0, <Uint8List?>[vol, ...ChunkMesher.noNeighbours]);
        final totalQuads = mesh.solidQuadCount + mesh.liquidQuadCount + mesh.cutoutQuadCount + mesh.glowQuadCount;
        expect(totalQuads, greaterThan(0), reason: 'Shape index ${ChunkMesher.shapeIndices[i]} produced 0 quads');
      }
    });

    test('TerrainLightSolver with lighting=false fills sky light to max and clears glow', () {
      final scratch = TerrainMesherScratch.shared();
      final opaque = Uint8List(256)..[terrainSentinelId] = 1;
      final solver = TerrainLightSolver(
        opaque256: opaque,
        shape: Uint8List(256),
        emission: Uint8List(256),
        lighting: false,
      );
      solver.compute(scratch, topY: 10, prevTopY: 10, fullSkySeed: false);
      expect(scratch.sky[terrainCellIndex(0, 0, 0)], terrainMaxLight);
      expect(scratch.glow[terrainCellIndex(0, 0, 0)], 0);
    });

    test('16^3 section skipping matches full scan bit-for-bit and skips enclosed opaque/empty sections', () {
      final table = VoxelBlockTable([
        const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0, g: 0, b: 0), // 0 air
        const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
        const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.3, g: 0.7, b: 0.2), // 2 grass
        const VoxelBlockDef(
          shape: BlockShape.cube,
          solid: true,
          opaque: true,
          emission: 15,
          r: 1,
          g: 0.9,
          b: 0.4,
        ), // 3 glowstone (opaque emitter — must NOT be skipped!)
      ]);

      final vol = Uint8List(ChunkSize.volume);
      // Sections 0..2 (y=0..47): solid stone underground
      // Section 3 (y=48..63): surface at y=50, empty above
      // Section 4 (y=64..79): completely empty
      // Section 5 (y=80..95): floating island at y=84 so topY >= 84 forces section 4 to be skipped as empty
      for (var z = 0; z < ChunkSize.sizeZ; z++) {
        for (var x = 0; x < ChunkSize.sizeX; x++) {
          for (var y = 0; y < 50; y++) {
            vol[ChunkSize.index(x, y, z)] = 1;
          }
          vol[ChunkSize.index(x, 50, z)] = 2;
        }
      }
      vol[ChunkSize.index(8, 84, 8)] = 2;
      // Place an opaque glowstone block in section 1 (y=20) — section 1 must NOT be skipped.
      vol[ChunkSize.index(5, 20, 5)] = 3;

      final ring = List<Uint8List?>.filled(9, vol);
      final mesher = table.mesher(lighting: true);

      ChunkMesher.skipSections = false;
      final reference = mesher.buildPacked(0, 0, ring);
      expect(mesher.lastSkippedSections, 0);

      ChunkMesher.skipSections = true;
      final optimized = mesher.buildPacked(0, 0, ring);
      // Sections 0, 2 (enclosed stone) and section 4 (empty below floating block) = 3 skipped!
      expect(mesher.lastSkippedSections, 3);

      expect(optimized.solidQuads, reference.solidQuads);
      expect(optimized.liquidQuads, reference.liquidQuads);
      expect(optimized.cutoutQuads, reference.cutoutQuads);
      expect(optimized.glowQuads, reference.glowQuads);
      expect(optimized.sky, reference.sky);
      expect(optimized.block, reference.block);
      expect(optimized.aoVerts, reference.aoVerts);
      expect(optimized.minY, reference.minY);
      expect(optimized.maxY, reference.maxY);
    });

    test('ring-buffer light queue drains cleanly even when fullSkySeed exceeds queue capacity', () {
      final table = VoxelBlockTable([
        const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0, g: 0, b: 0),
        const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5),
      ]);
      // Stone roof at y = 10 with a 1x1 skylight hole at (8, 10, 8), so activeTop = 127
      // seeds ~270k lit cells (> 131,072 ring-buffer capacity) under fullSkySeed = true.
      final vol = Uint8List(ChunkSize.volume);
      for (var z = 0; z < ChunkSize.sizeZ; z++) {
        for (var x = 0; x < ChunkSize.sizeX; x++) {
          vol[ChunkSize.index(x, 0, z)] = 1;
          if (!(x == 8 && z == 8)) {
            vol[ChunkSize.index(x, 10, z)] = 1;
          }
        }
      }
      final mesher = table.mesher(lighting: true);
      ChunkMesher.fullSkySeed = false;
      final fast = mesher.buildPacked(0, 0, <Uint8List?>[vol, ...ChunkMesher.noNeighbours]);
      ChunkMesher.fullSkySeed = true;
      final full = mesher.buildPacked(0, 0, <Uint8List?>[vol, ...ChunkMesher.noNeighbours]);
      ChunkMesher.fullSkySeed = false;

      expect(fast.sky, orderedEquals(full.sky));
      expect(full.sky[ChunkSize.index(8, 9, 8)], 15);
      expect(full.sky[ChunkSize.index(7, 9, 8)], 14);
    });
  });
}
