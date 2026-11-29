import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/voxel_engine.dart';

void main() {
  test('CaveCarver CaveChunkGrid matches CaveCarver.carved bit-for-bit across boundaries', () {
    final carver = CaveCarver(
      cave: simplexNoise(2024 ^ 0x6789ABC, 0.050, 2),
      cavern: simplexNoise(2024 ^ 0x789ABCD, 0.020, 2),
      seaLevel: 20,
    );
    final grid = carver.createChunkGrid();

    for (final (cx, cz) in const [(-3, -2), (-1, 0), (0, 0), (2, -1)]) {
      final ox = cx * ChunkSize.sizeX;
      final oz = cz * ChunkSize.sizeZ;
      const surface = 72;
      grid.fillChunk(ox, oz, surface);
      for (var z = 0; z < ChunkSize.sizeZ; z++) {
        for (var x = 0; x < ChunkSize.sizeX; x++) {
          for (var y = 2; y < surface; y++) {
            expect(
              grid.carvedLocal(x, y, z, surface),
              carver.carved(ox + x, y, oz + z, surface),
              reason: 'mismatch at ($cx,$cz) local ($x,$y,$z)',
            );
          }
        }
      }
    }
  });

  test('CaveCarver CaveChunkGrid handles negative cavernBelowY and low maxSurfaceY < 3 without stale data', () {
    final carver = CaveCarver(
      cave: simplexNoise(2024 ^ 0x6789ABC, 0.050, 2),
      cavern: simplexNoise(2024 ^ 0x789ABCD, 0.020, 2),
      seaLevel: -10,
      minDepth: 0,
      cavernBelowY: -10,
    );
    final grid = carver.createChunkGrid();
    grid.fillChunk(0, 0, 60);
    grid.fillChunk(16, 0, 2);

    for (var lz = 0; lz < ChunkSize.sizeZ; lz++) {
      for (var lx = 0; lx < ChunkSize.sizeX; lx++) {
        expect(
          grid.carvedLocal(lx, 1, lz, 2),
          carver.carved(16 + lx, 1, lz, 2),
          reason: 'mismatch at local ($lx, 1, $lz)',
        );
      }
    }
  });

  test('SpecGenerator 2D column cache, TreePrefabCache, and PrefabStructure generate deterministically without border seams', () {
    final ids = <String, int>{
      'air': 0,
      'bedrock': 1,
      'stone': 2,
      'dirt': 3,
      'grass': 4,
      'water': 5,
      'log': 6,
      'leaves': 7,
      'vine': 8,
    };
    final hut = VoxelPrefab.fromCells(
      width: 3,
      height: 2,
      depth: 3,
      anchorX: 1,
      anchorY: 0,
      anchorZ: 1,
      cells: const [
        (x: 0, y: 0, z: 0, value: 1),
        (x: 2, y: 0, z: 2, value: 1),
        (x: 1, y: 1, z: 1, value: 2),
      ],
    );
    final spec = WorldGenSpec(
      biomes: const [
        Biome(
          'forest',
          top: 'grass',
          under: 'dirt',
          trees: [
            TreeSpec.oak(log: 'log', leaves: 'leaves', minHeight: 5, maxHeight: 7),
            TreeSpec(TreeShape.jungle, log: 'log', leaves: 'leaves', vines: 'vine', minHeight: 9, maxHeight: 11),
          ],
          treeChance: 18,
        ),
      ],
      structures: [
        StructureSpec(
          'hut',
          PrefabStructure(
            prefab: hut,
            paletteByName: const {1: 'stone', 2: 'leaves'},
          ),
          chance: 1.0,
          regionChunks: 2,
        ),
      ],
    );

    final genA = spec.compile(ids, 2024);
    final genB = spec.compile(ids, 2024);

    // Column heights & biomes stay identical whether queried before or after chunk generation.
    final preHeights = [
      for (var z = -16; z < 16; z += 3)
        for (var x = -16; x < 16; x += 3) (x, z, genA.surfaceHeight(x, z), genA.biomeAt(x, z).name),
    ];

    final chunksA = <ChunkPos, Uint8List>{};
    for (var cz = -2; cz <= 1; cz++) {
      for (var cx = -2; cx <= 1; cx++) {
        chunksA[(x: cx, z: cz)] = genA.generateIn(cx, cz, 0);
      }
    }
    // Reverse generation order on genB must produce byte-identical chunks despite caches.
    for (var cz = 1; cz >= -2; cz--) {
      for (var cx = 1; cx >= -2; cx--) {
        final b = genB.generateIn(cx, cz, 0);
        expect(b, equals(chunksA[(x: cx, z: cz)]), reason: 'chunk ($cx,$cz) order-independent determinism');
      }
    }

    for (final (x, z, h, biome) in preHeights) {
      expect(genA.surfaceHeight(x, z), h);
      expect(genA.biomeAt(x, z).name, biome);
    }

    // Verify PrefabStructure stamped blocks cleanly via ChunkWriter.placePrefab.
    final buf = Uint8List(ChunkSize.volume);
    final writer = ChunkWriter(buf, 0, 0);
    writer.placePrefab(hut, 15, 20, 15, palette: [0, 2, 7]);
    expect(buf[ChunkSize.index(14, 20, 14)], 2);
    // (16, 20, 16) lies cleanly clipped in chunk (1, 0) / (1, 1) without throwing.
  });
}
