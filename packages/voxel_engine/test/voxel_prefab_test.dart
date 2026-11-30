import 'dart:collection';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/codec.dart';
import 'package:voxel_engine/core.dart';

final class _MemoryVoxelWorld implements VoxelQuery {
  _MemoryVoxelWorld(this.table);

  @override
  final VoxelBlockTable table;
  final Map<IVec3, int> cells = HashMap();

  @override
  int getBlockXYZ(int x, int y, int z) => cells[IVec3(x, y, z)] ?? 0;

  void setCell(int x, int y, int z, int value) {
    if (value == 0) {
      cells.remove(IVec3(x, y, z));
    } else {
      cells[IVec3(x, y, z)] = value;
    }
  }
}

void main() {
  test('VoxelPrefab stamps into VoxelQuery world with negative anchors and overwrite modes', () {
    final model = VoxelModel(width: 3, height: 4, depth: 3)
      ..setBlock(1, 0, 1, 0xFF000005)
      ..setBlock(0, 2, 1, 0xFF000008)
      ..setBlock(2, 2, 1, 0xFF000008);
    final tree = VoxelPrefab.fromModel(model, anchorX: 1, anchorY: 0, anchorZ: 1);
    expect(tree.cellCount, 3);

    final world = _MemoryVoxelWorld(
      VoxelBlockTable([
        const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0),
      ]),
    );
    world.setCell(-2, 12, -5, 99); // Pre-existing cell at canopy spot.

    final skipped = tree.stampIntoWorld(world, world.setCell, -1, 10, -5, overwrite: false);
    expect(skipped, 2);
    expect(world.getBlockXYZ(-1, 10, -5), 0xFF000005);
    expect(world.getBlockXYZ(-2, 12, -5), 99);
    expect(world.getBlockXYZ(0, 12, -5), 0xFF000008);

    final overwritten = tree.stampIntoWorld(world, world.setCell, -1, 10, -5, overwrite: true);
    expect(overwritten, 1);
    expect(world.getBlockXYZ(-2, 12, -5), 0xFF000008);
  });

  test('VoxelPrefab.stampIntoColumnBytes clips strictly to column AABB', () {
    final prefab = VoxelPrefab.fromCells(
      width: 4,
      height: 2,
      depth: 2,
      cells: [for (var x = 0; x < 4; x++) (x: x, y: 0, z: 0, value: 42)],
    );

    // Stamp at x = -2 (crosses chunk -1 [x=-2,-1] and chunk 0 [x=0,1]).
    final colNeg = Uint8List(128 * 256);
    final writtenNeg = prefab.stampIntoColumnBytes(
      colNeg,
      columnCx: -1,
      columnCz: 0,
      originX: -2,
      originY: 10,
      originZ: 0,
    );
    expect(writtenNeg, 2);
    expect(colNeg[14 + 16 * (0 + 16 * 10)], 42);
    expect(colNeg[15 + 16 * (0 + 16 * 10)], 42);
    expect(colNeg[0 + 16 * (0 + 16 * 10)], 0);

    final colPos = Uint8List(128 * 256);
    final writtenPos = prefab.stampIntoColumnBytes(
      colPos,
      columnCx: 0,
      columnCz: 0,
      originX: -2,
      originY: 10,
      originZ: 0,
    );
    expect(writtenPos, 2);
    expect(colPos[0 + 16 * (0 + 16 * 10)], 42);
    expect(colPos[1 + 16 * (0 + 16 * 10)], 42);
  });
}
