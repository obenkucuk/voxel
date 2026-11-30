import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/worldgen.dart';
import 'package:voxel_gameplay/structures.dart';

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

  test('WorldGenSpec generates deterministic terrain with built-in Well structure', () {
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
      for (var z = 0; z < ChunkSize.sizeZ; z++) {
        for (var x = 0; x < ChunkSize.sizeX; x++) {
          expect(outA[ChunkSize.index(x, 0, z)], ids['bedrock']);
        }
      }
    }

    final origin = genA.generateIn(0, 0, 0);
    expect(origin[ChunkSize.index(0, 49, 0)], ids['grass']);
    expect(origin[ChunkSize.index(0, 50, 0)], ids['air']);
  });
}
