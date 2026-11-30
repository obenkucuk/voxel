import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_gameplay/signals.dart';
import 'package:voxel_gameplay/simulation.dart';

class _SignalWorld implements VoxelEditor {
  _SignalWorld(this.table);

  final Map<IVec3, int> cells = {};
  void Function(IVec3 cell, int old, int id)? onSet;

  @override
  final VoxelBlockTable table;

  @override
  int getBlockXYZ(int x, int y, int z) => cells[IVec3(x, y, z)] ?? VoxelBlockTable.air;

  @override
  bool setBlock(IVec3 cell, int id) {
    final old = getBlockXYZ(cell.x, cell.y, cell.z);
    if (old == id) return false;
    if (id == VoxelBlockTable.air) {
      cells.remove(cell);
    } else {
      cells[cell] = id;
    }
    onSet?.call(cell, old, id);
    return true;
  }
}

void main() {
  const air = 0;
  const stone = 1;
  const wireOff = 2;
  const wireOn = 3;
  const leverOff = 4;
  const leverOn = 5;
  const buttonOff = 6;
  const buttonOn = 7;
  const plate = 8;
  const lampOff = 9;
  const lampOn = 10;

  VoxelBlockTable makeTable() => VoxelBlockTable([
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0, g: 0, b: 0), // 0 air
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
    const VoxelBlockDef(shape: BlockShape.wire, solid: false, opaque: false, r: 0.4, g: 0, b: 0), // 2 wireOff
    const VoxelBlockDef(shape: BlockShape.wire, solid: false, opaque: false, r: 1, g: 0, b: 0), // 3 wireOn
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0.5, g: 0.4, b: 0.3), // 4 leverOff
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0.8, g: 0.4, b: 0.3), // 5 leverOn
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0.5, g: 0.5, b: 0.5), // 6 buttonOff
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0.9, g: 0.5, b: 0.5), // 7 buttonOn
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0.6, g: 0.6, b: 0.6), // 8 plate
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.3, g: 0.3, b: 0.2), // 9 lampOff
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 1, g: 1, b: 0.6), // 10 lampOn
  ]);

  group('SignalNetwork', () {
    test('propagates decaying wire strength, handles loops without hanging, and turns off on source toggle', () {
      final world = _SignalWorld(makeTable());
      final rules = SignalRules(
        wireOff: wireOff,
        wireOn: wireOn,
        sources: const {leverOn, buttonOn},
        pressSources: const {plate},
        toggles: const {leverOff: leverOn, leverOn: leverOff},
        buttons: const {buttonOff: (pressed: buttonOn, seconds: 0.5)},
        reactions: {
          lampOff: (net, c, id) {
            if (net.isPowered(c)) world.setBlock(c, lampOn);
          },
          lampOn: (net, c, id) {
            if (!net.isPowered(c)) world.setBlock(c, lampOff);
          },
        },
        maxStrength: 4,
        period: 0.1,
      );
      final net = SignalNetwork(world, rules);
      world.onSet = net.touch;

      // Build a loop + tail: lever at (0,0,0), wires along x=1..5, plus a cycle at z=1
      world.setBlock(const IVec3(0, 0, 0), leverOff);
      for (var x = 1; x <= 5; x++) {
        world.setBlock(IVec3(x, 0, 0), wireOff);
      }
      world.setBlock(const IVec3(1, 0, 1), wireOff);
      world.setBlock(const IVec3(2, 0, 1), wireOff);
      world.setBlock(const IVec3(4, 0, 1), lampOff);

      // Flip lever on
      expect(net.use(const IVec3(0, 0, 0)), isTrue);
      net.tick(0.1);

      expect(net.strengthAt(const IVec3(1, 0, 0)), 4);
      expect(net.strengthAt(const IVec3(2, 0, 0)), 3);
      expect(net.strengthAt(const IVec3(3, 0, 0)), 2);
      expect(net.strengthAt(const IVec3(4, 0, 0)), 1);
      // Beyond maxStrength=4 -> unpowered
      expect(net.strengthAt(const IVec3(5, 0, 0)), 0);
      expect(world.getBlockXYZ(5, 0, 0), wireOff);
      // Lamp beside x=4 powered wire lights up
      expect(world.getBlockXYZ(4, 0, 1), lampOn);

      // Flip lever off -> everything de-energizes
      expect(net.use(const IVec3(0, 0, 0)), isTrue);
      net.tick(0.1);
      expect(net.strengthAt(const IVec3(1, 0, 0)), 0);
      expect(world.getBlockXYZ(4, 0, 1), lampOff);
    });

    test('button auto-releases after timeout and opaque ceiling blocks staircase climb', () {
      final world = _SignalWorld(makeTable());
      final rules = SignalRules(
        wireOff: wireOff,
        wireOn: wireOn,
        sources: const {buttonOn},
        buttons: const {buttonOff: (pressed: buttonOn, seconds: 0.25)},
        maxStrength: 5,
        period: 0.1,
      );
      final net = SignalNetwork(world, rules);
      world.onSet = net.touch;

      // Button -> wire(1,0,0) -> climbs to wire(2,1,0)
      world.setBlock(const IVec3(0, 0, 0), buttonOff);
      world.setBlock(const IVec3(1, 0, 0), wireOff);
      world.setBlock(const IVec3(2, 0, 0), stone);
      world.setBlock(const IVec3(2, 1, 0), wireOff);

      expect(net.use(const IVec3(0, 0, 0)), isTrue);
      net.tick(0.1);
      expect(net.strengthAt(const IVec3(2, 1, 0)), 4);

      // Place opaque ceiling above (1,0,0) -> breaks staircase link
      world.setBlock(const IVec3(1, 1, 0), stone);
      net.tick(0.1);
      expect(net.strengthAt(const IVec3(2, 1, 0)), 0);

      // Wait past button timeout -> button returns to buttonOff and wire turns off
      net.tick(0.2);
      net.tick(0.1);
      expect(world.getBlockXYZ(0, 0, 0), buttonOff);
      expect(net.strengthAt(const IVec3(1, 0, 0)), 0);
      expect(net.use(const IVec3(9, 9, 9)), isFalse);
      expect(world.getBlockXYZ(9, 9, 9), air);
    });

    test('pressure plate powers only while pressed and respects networkCap', () {
      final world = _SignalWorld(makeTable());
      final rules = SignalRules(
        wireOff: wireOff,
        wireOn: wireOn,
        pressSources: const {plate},
        maxStrength: 15,
        period: 0.1,
        networkCap: 3,
      );
      final net = SignalNetwork(world, rules);
      world.onSet = net.touch;

      world.setBlock(const IVec3(0, 0, 0), plate);
      for (var x = 1; x <= 6; x++) {
        world.setBlock(IVec3(x, 0, 0), wireOff);
      }

      net.setPressed({const IVec3(0, 0, 0)});
      net.tick(0.1);
      expect(net.strengthAt(const IVec3(1, 0, 0)), 15);
      // Capped at 3 flooded wire cells -> cell 6 must remain unpowered
      expect(net.strengthAt(const IVec3(6, 0, 0)), 0);

      net.setPressed(const {});
      net.tick(0.1);
      expect(net.strengthAt(const IVec3(1, 0, 0)), 0);
    });
  });

  group('RailGraph', () {
    test('handles straight, curve, slope connections and fallback for powered rails', () {
      final graph = RailGraph(const {
        1: RailVariant('rail', 'ns'),
        2: RailVariant('rail', 'ew'),
        3: RailVariant('rail', 'ne'),
        4: RailVariant('rail', 'slope_e'),
        5: RailVariant('powered', 'ns'),
        6: RailVariant('powered', 'ew'),
        7: RailVariant('powered', 'ns', on: true),
        8: RailVariant('powered', 'ew', on: true),
      });

      expect(graph.isRail(1), isTrue);
      expect(graph.isRail(99), isFalse);
      expect(graph.isSlope(4), isTrue);
      expect(graph.isSlope(1), isFalse);
      expect(graph.connections(3), const [IVec3(0, 0, -1), IVec3(1, 0, 0)]);
      // Powered rail lacks curves -> falls back to nearest straight preserving state
      expect(graph.withShape(7, 'ne'), 8);
      expect(graph.withShape(7, 'slope_n'), 7);
    });
  });
}
