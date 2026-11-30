import 'package:test/test.dart';
import 'package:voxel_engine/worldgen.dart';
import 'package:voxel_gameplay/structures.dart';

void main() {
  final ids = <String, int>{
    'air': 0,
    'bedrock': 1,
    'stone': 2,
    'dirt': 3,
    'grass': 4,
    'water': 5,
    'cobble': 6,
    'mossy': 7,
    'planks': 8,
    'log': 9,
    'fence': 10,
    'ladder': 11,
    'torch': 12,
    'chest': 13,
    'cloth': 14,
    'plate': 15,
    'tnt': 16,
    'spawner': 17,
    'relic': 18,
    'gold': 19,
    'rail': 20,
    'glass': 21,
    'bed': 22,
    'path': 23,
    'flower': 24,
  };

  group('Built-in WorldGen Structures', () {
    final structures = <String, Structure>{
      'tower': const Tower(
        walls: 'cobble',
        floor: 'planks',
        ladder: 'ladder',
        mossy: 'mossy',
        chest: 'chest',
        light: 'torch',
      ),
      'ruins': const Ruins(
        floor: 'cobble',
        ground: 'grass',
        walls: 'cobble',
        mossy: 'mossy',
        plants: ['flower'],
        chest: 'chest',
      ),
      'camp': const Camp(cloth: 'cloth', poles: 'fence', chest: 'chest', light: 'torch'),
      'temple': const Temple(stone: 'cobble', chest: 'chest', light: 'torch', plate: 'plate', trap: 'tnt'),
      'dungeon': const Dungeon(
        walls: 'cobble',
        ladder: 'ladder',
        mossy: 'mossy',
        light: 'torch',
        spawner: 'spawner',
        chest: 'chest',
        relic: 'relic',
        treasure: 'gold',
      ),
      'mine': const Mine(
        frame: 'planks',
        posts: 'fence',
        roof: 'planks',
        ladder: 'ladder',
        beams: 'log',
        walls: 'cobble',
        rail: 'rail',
        light: 'torch',
        chest: 'chest',
        spawner: 'spawner',
        veins: {'gold': 5},
      ),
      'village': const Village(
        floor: 'planks',
        walls: 'cobble',
        corners: 'log',
        roof: 'planks',
        path: 'path',
        wellRim: 'cobble',
        water: 'water',
        window: 'glass',
        chest: 'chest',
        bed: 'bed',
        torch: 'torch',
      ),
    };

    for (final entry in structures.entries) {
      test('${entry.key} generates deterministically across chunk borders without errors', () {
        final regionChunks = (entry.value.radius * 2) ~/ 16 + 2;
        final spec = WorldGenSpec(
          terrain: const TerrainRecipe.flat(48),
          biomes: const [Biome('plains', top: 'grass', under: 'dirt')],
          caves: CaveSpec.none,
          structures: [StructureSpec(entry.key, entry.value, chance: 1.0, regionChunks: regionChunks)],
        );

        final genA = spec.compile(ids, 2024);
        final genB = spec.compile(ids, 2024);
        var stampedNonTerrain = 0;

        for (var cz = 0; cz < regionChunks; cz++) {
          for (var cx = 0; cx < regionChunks; cx++) {
            final a = genA.generateIn(cx, cz, 0);
            final b = genB.generateIn(cx, cz, 0);
            expect(a, b, reason: '${entry.key} non-deterministic at ($cx, $cz)');
            for (var i = 0; i < a.length; i++) {
              final id = a[i];
              if (id != ids['air'] && id != ids['stone'] && id != ids['dirt'] && id != ids['grass']) {
                stampedNonTerrain++;
              }
            }
          }
        }
        expect(stampedNonTerrain, greaterThan(0), reason: '${entry.key} stamped no structure blocks in region');
      });
    }

    test('structure with unknown block id is rejected at compile time', () {
      const badSpec = WorldGenSpec(
        biomes: [Biome('plains', top: 'grass', under: 'dirt')],
        structures: [StructureSpec('bad_camp', Camp(cloth: 'missing_cloth', poles: 'fence'))],
      );
      expect(() => badSpec.compile(ids, 1), throwsArgumentError);
    });
  });
}
