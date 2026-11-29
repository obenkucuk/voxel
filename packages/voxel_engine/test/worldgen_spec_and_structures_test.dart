import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/worldgen.dart';

void main() {
  final ids = <String, int>{
    'air': 0,
    'bedrock': 1,
    'stone': 2,
    'deepslate': 3,
    'dirt': 4,
    'grass': 5,
    'sand': 6,
    'water': 7,
    'coal_ore': 8,
    'cobble': 9,
    'planks': 10,
    'fence': 11,
    'log': 12,
    'leaves': 13,
    'torch': 14,
  };

  group('WorldGenSpec & SpecGenerator', () {
    test('rejects empty biomes, unknown block names, and invalid cavern combinations at compile time', () {
      expect(() => const WorldGenSpec(biomes: []).compile(ids, 1), throwsArgumentError);
      expect(
        () => const WorldGenSpec(
          biomes: [Biome('p', top: 'missing', under: 'dirt')],
        ).compile(ids, 1),
        throwsArgumentError,
      );
      expect(
        () => const WorldGenSpec(
          biomes: [Biome('p', top: 'grass', under: 'dirt')],
          stone: 'missing',
        ).compile(ids, 1),
        throwsArgumentError,
      );
      expect(
        () => const WorldGenSpec(
          biomes: [Biome('p', top: 'grass', under: 'dirt')],
          ores: [Ore('missing_ore', share: 0.1)],
        ).compile(ids, 1),
        throwsArgumentError,
      );
      // Cavern with caves enabled must fail validation
      expect(
        () => const WorldGenSpec(
          biomes: [Biome('c', top: 'stone', under: 'stone')],
          cavern: CavernSpec(),
        ).compile(ids, 1),
        throwsArgumentError,
      );
    });

    test('generates deterministic terrain with bedrock, strata, plaza flattening, and structures', () {
      const spec = WorldGenSpec(
        seaLevel: 44,
        bedrock: 'bedrock',
        biomes: [
          Biome('desert', top: 'sand', under: 'sand', climate: Climate(minTemperature: 0.2)),
          Biome('plains', top: 'grass', under: 'dirt'),
        ],
        ocean: Biome('ocean', top: 'sand', under: 'sand'),
        beach: Biome('beach', top: 'sand', under: 'sand'),
        strata: [Stratum('deepslate', belowY: 16)],
        ores: [Ore('coal_ore', share: 0.15)],
        plaza: Plaza(minX: -12, minZ: -12, maxX: 12, maxZ: 12, height: 50, biome: 'plains'),
        structures: [
          StructureSpec(
            'well',
            Well(rim: 'cobble', water: 'water', posts: 'fence', roof: 'planks'),
            chance: 1.0,
            regionChunks: 2,
          ),
        ],
      );

      final genA = spec.compile(ids, 2024);
      final genB = spec.compile(ids, 2024);

      for (final (cx, cz) in const [(-2, -2), (-1, 0), (0, 0), (1, 1)]) {
        final outA = genA.generateIn(cx, cz, 0);
        final outB = genB.generateIn(cx, cz, 0);
        expect(outA, outB, reason: 'Determinism failed at chunk ($cx, $cz)');
        // y = 0 must be bedrock across every column
        for (var z = 0; z < ChunkSize.sizeZ; z++) {
          for (var x = 0; x < ChunkSize.sizeX; x++) {
            expect(outA[ChunkSize.index(x, 0, z)], ids['bedrock']);
          }
        }
      }

      // Plaza at origin (0, 0) has height=50 (first air cell at y=50, grass at y=49)
      final origin = genA.generateIn(0, 0, 0);
      expect(origin[ChunkSize.index(0, 49, 0)], ids['grass']);
      expect(origin[ChunkSize.index(0, 50, 0)], ids['air']);
    });

    test('CavernSpec produces a roofed underworld with bedrock floor and roof', () {
      const spec = WorldGenSpec(
        seaLevel: 12,
        biomes: [Biome('cavern', top: 'stone', under: 'stone')],
        bedrock: 'bedrock',
        caves: CaveSpec.none,
        cavern: CavernSpec(floor: 7, roof: 100),
      );
      final gen = spec.compile(ids, 99);
      final out = gen.generateIn(0, 0, 0);

      // Floor at y=0 and roof at y=100+ are solid bedrock/stone
      expect(out[ChunkSize.index(8, 0, 8)], ids['bedrock']);
      expect(out[ChunkSize.index(8, 100, 8)], isNot(ids['air']));
      // Open cavern air exists somewhere across the chunk between floor and roof
      var airCount = 0;
      for (var y = 14; y < 95; y++) {
        for (var z = 0; z < ChunkSize.sizeZ; z += 4) {
          for (var x = 0; x < ChunkSize.sizeX; x += 4) {
            if (out[ChunkSize.index(x, y, z)] == ids['air']) airCount++;
          }
        }
      }
      expect(airCount, greaterThan(0));
    });
  });
}
