import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_gameplay/content.dart';

class _TestWorld implements VoxelQuery {
  _TestWorld(this.table);

  final Map<IVec3, int> cells = {};

  @override
  final VoxelBlockTable table;

  @override
  int getBlockXYZ(int x, int y, int z) => cells[IVec3(x, y, z)] ?? VoxelBlockTable.air;
}

void main() {
  BlockType air() => BlockType.rgb('air', 0, 0, 0, solid: false, opaque: false, holdable: false);

  BlockType stone() => BlockType.rgb('stone', 0.5, 0.5, 0.5, tags: const {'rock'});

  group('BlockRegistry', () {
    test('rejects invalid air, duplicates, >256 blocks, and dangling references', () {
      expect(() => BlockRegistry<BlockType>([]), throwsArgumentError);
      expect(() => BlockRegistry([stone()]), throwsArgumentError);
      expect(
        () => BlockRegistry([BlockType.rgb('air', 0, 0, 0, solid: false, shape: BlockShape.cross)]),
        throwsArgumentError,
      );
      expect(() => BlockRegistry([air(), stone(), stone()]), throwsArgumentError);

      final tooMany = [air(), for (var i = 0; i < 256; i++) BlockType.rgb('b_$i', 1, 1, 1)];
      expect(() => BlockRegistry(tooMany), throwsArgumentError);

      expect(() => BlockRegistry([air(), BlockType.rgb('torch', 1, 1, 0, onWall: 'missing')]), throwsArgumentError);
      expect(() => BlockRegistry([air(), BlockType.rgb('lever', 1, 1, 0, usedInto: 'missing')]), throwsArgumentError);
      expect(
        () => BlockRegistry([air(), BlockType.rgb('sapling', 0, 1, 0, grows: const Growth('missing', seconds: 10.0))]),
        throwsArgumentError,
      );
      expect(
        () => BlockRegistry([
          air(),
          BlockType.rgb('dirt', 0.5, 0.3, 0.1, turnsWith: const {'hoe': 'missing'}),
        ]),
        throwsArgumentError,
      );
      expect(
        () => BlockRegistry([
          air(),
          BlockType.rgb('flower', 1, 0, 0, support: const Support.below(on: {'missing'})),
        ]),
        throwsArgumentError,
      );
    });

    test('resolves ids, tags, replaceability, liquids, and support rules accurately', () {
      final reg = BlockRegistry([
        air(),
        stone(),
        BlockType.rgb('water', 0, 0.3, 0.9, solid: false, opaque: false, shape: BlockShape.liquid, liquid: 'water'),
        BlockType.rgb(
          'water_flow',
          0,
          0.3,
          0.9,
          solid: false,
          opaque: false,
          shape: BlockShape.liquid,
          liquid: 'water',
          liquidSource: false,
        ),
        BlockType.rgb('lava', 1, 0.3, 0, solid: false, opaque: false, shape: BlockShape.liquid, liquid: 'lava'),
        BlockType.rgb(
          'flower',
          1,
          0,
          0,
          solid: false,
          opaque: false,
          shape: BlockShape.flower,
          support: const Support.below(on: {'stone'}),
        ),
        BlockType.rgb('wall_torch', 1, 0.9, 0.4, solid: false, opaque: false, support: const Support.side()),
      ]);

      expect(reg.indexOf('stone'), 1);
      expect(() => reg.indexOf('unknown'), throwsArgumentError);
      expect(reg.withTag('rock'), [1]);
      expect(reg.isReplaceable(BlockRegistry.air), isTrue);
      expect(reg.isReplaceable(reg.indexOf('flower')), isTrue);
      expect(reg.isReplaceable(reg.indexOf('water')), isTrue);
      expect(reg.isReplaceable(reg.indexOf('stone')), isFalse);

      expect(reg.flowingOf('water'), reg.indexOf('water_flow'));
      expect(() => reg.flowingOf('lava'), throwsStateError);
      expect(() => reg.flowingOf('unknown'), throwsStateError);

      final world = _TestWorld(reg.table);
      final flowerId = reg.indexOf('flower');
      final wallTorchId = reg.indexOf('wall_torch');

      expect(reg.stands(world, const IVec3(0, 1, 0), flowerId), isFalse);
      world.cells[const IVec3(0, 0, 0)] = reg.indexOf('stone');
      expect(reg.stands(world, const IVec3(0, 1, 0), flowerId), isTrue);

      expect(reg.stands(world, const IVec3(5, 5, 5), wallTorchId), isFalse);
      world.cells[const IVec3(6, 5, 5)] = reg.indexOf('stone');
      expect(reg.stands(world, const IVec3(5, 5, 5), wallTorchId), isTrue);
    });
  });

  group('ItemRegistry & Inventory & RecipeBook', () {
    test('rejects duplicate item ids and unknown lookups', () {
      final reg = ItemRegistry([ItemType.rgb('stick', 0.5, 0.3, 0.1)]);
      expect(reg.has('stick'), isTrue);
      expect(() => reg['missing'], throwsArgumentError);
      expect(() => ItemRegistry([ItemType.rgb('dup', 1, 1, 1), ItemType.rgb('dup', 0, 0, 0)]), throwsArgumentError);
    });

    test('inventory stacking, overflow, wear/break, and listener notifications', () {
      final inv = Inventory(
        capacity: 2,
        hotbarSize: 2,
        stackSize: (id) => id == 'pick' ? 1 : 4,
        maxDurability: (id) => id == 'pick' ? 3 : 0,
      );
      var events = 0;
      inv.listeners.add(() => events++);

      expect(inv.add('wood', 6), 0);
      expect(inv.countAt(0), 4);
      expect(inv.countAt(1), 2);
      expect(inv.add('wood', 5), 3); // 2 fit in slot 1, 3 overflow
      expect(inv.countOf('wood'), 8);
      expect(inv.roomFor('wood', 10), 0);

      // Atomic remove: refuses when insufficient without mutating, succeeds on exact amount
      expect(inv.remove('wood', 99), isFalse);
      expect(inv.countOf('wood'), 8);
      expect(inv.remove('wood', 8), isTrue);
      expect(inv.countOf('wood'), 0);
      expect(inv.isEmptySlot(0), isTrue);

      // Tool durability wear & break
      expect(inv.add('pick', 1), 0);
      expect(inv.durAt(0), 3);
      expect(inv.wear(0, 2), isFalse);
      expect(inv.durAt(0), 1);
      expect(inv.wear(0, 1), isTrue);
      expect(inv.isEmptySlot(0), isTrue);
      expect(inv.wear(0, 1), isFalse);
      expect(events, greaterThan(0));
    });

    test('RecipeBook respects stations and refuses missing ingredients without mutating', () {
      const planks = Recipe('planks', 4, {'log': 1});
      const furnaceBar = Recipe('iron_bar', 1, {'iron_ore': 1, 'coal': 1}, station: 'furnace');
      final book = RecipeBook([planks, furnaceBar]);

      expect(book.available(''), [planks]);
      expect(book.available('furnace'), [planks, furnaceBar]);

      final inv = Inventory(capacity: 4, stackSize: (_) => 16);
      inv.add('iron_ore', 1);
      expect(book.canCraft(furnaceBar, inv), isFalse);
      expect(book.craft(furnaceBar, inv), isFalse);
      expect(inv.countOf('iron_ore'), 1);

      inv.add('coal', 2);
      expect(book.craft(furnaceBar, inv), isTrue);
      expect(inv.countOf('iron_ore'), 0);
      expect(inv.countOf('coal'), 1);
      expect(inv.countOf('iron_bar'), 1);

      // Full inventory with no room for result refuses craft without losing ingredients
      final tight = Inventory(capacity: 1, stackSize: (_) => 2);
      tight.add('log', 2);
      expect(book.craft(planks, tight), isFalse);
      expect(tight.countOf('log'), 2);
      expect(tight.countOf('planks'), 0);
    });
  });

  group('LootTable & StatusEffects', () {
    test('LootTable validates oneOf probability sum and produces deterministic rolls', () {
      const bad = LootTable.oneOf([LootEntry('a', 1, 1, 0.7), LootEntry('b', 1, 1, 0.5)]);
      expect(bad.check, throwsArgumentError);
      expect(() => bad.roll(math.Random(1)), throwsArgumentError);

      const good = LootTable.oneOf([LootEntry('gold', 2, 4, 0.5), LootEntry('iron', 1, 1, 0.5)]);
      final seed = LootTable.seedFor(const IVec3(10, 20, 30), 42);
      expect(seed, LootTable.seedFor(const IVec3(10, 20, 30), 42));
      final r1 = good.roll(math.Random(seed));
      final r2 = good.roll(math.Random(seed));
      expect(r1, r2);
      expect(r1.length, 1);
    });

    test('StatusEffects merges stronger/longer, ticks, modifies stats, clears bad, and round-trips JSON', () {
      final effects = StatusEffects({
        'poison': const EffectType('poison', 'Poison', 0, 1, 0, period: 1.0, damage: 2.0, bad: true),
        'haste': const EffectType(
          'haste',
          'Haste',
          1,
          1,
          0,
          stats: {'speed': StatModifier.multiply(0.5), 'reach': StatModifier.add(1.0)},
        ),
        'slow': const EffectType('slow', 'Slow', 0, 0, 1, bad: true, stats: {'speed': StatModifier.divide(1.0)}),
      });

      expect(() => effects.apply('unknown', 5.0), throwsArgumentError);
      effects.apply('poison', 2.5, 1.0);
      effects.apply('poison', 1.0, 2.0); // keeps longer time (2.5) and stronger power (2.0)
      expect(effects.timeLeft('poison'), 2.5);
      expect(effects.power('poison'), 2.0);

      effects.apply('haste', 5.0, 2.0); // speed * (1 + 0.5*2) = 2.0, reach + 2.0
      effects.apply('slow', 5.0, 1.0); // speed / (1 + 1.0*1) = / 2.0
      expect(effects.multiplier('speed'), closeTo(1.0, 1e-9));
      expect(effects.bonus('reach'), closeTo(2.0, 1e-9));

      final ev1 = effects.tick(1.0);
      expect(ev1.length, 1);
      expect(ev1.single.id, 'poison');
      expect(ev1.single.damage, closeTo(4.0, 1e-9));

      final json = effects.toJson();
      json['removed_effect'] = [10.0, 1.0];
      final restored = StatusEffects(effects.types)..fromJson(json);
      expect(restored.has('poison'), isTrue);
      expect(restored.has('removed_effect'), isFalse);

      expect(restored.hasBad, isTrue);
      expect(restored.clearBad(), 2);
      expect(restored.hasBad, isFalse);
      expect(restored.has('haste'), isTrue);
    });
  });

  group('MiningRules', () {
    test('mineTime safely clamps high tier and handles empty tierSpeed', () {
      final ore = BlockType.rgb('ore', 0.4, 0.4, 0.4, hardness: 18.0, tool: 'pick', tier: 1);
      final superPick = ItemType.rgb('super_pick', 0.2, 0.8, 0.9, tool: 'pick', tier: 99);

      const rules = MiningRules();
      expect(rules.mineTime(ore, superPick), closeTo(18.0 / 9.0, 1e-9));

      const emptySpeedRules = MiningRules(tierSpeed: []);
      expect(emptySpeedRules.mineTime(ore, superPick), closeTo(18.0, 1e-9));
    });
  });
}
