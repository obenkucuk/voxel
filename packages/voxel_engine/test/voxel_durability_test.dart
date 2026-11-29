import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

void main() {
  const red = 0xFFFF0000;
  const blue = 0xFF0000FF;

  test('default durability is implicit and follows occupancy', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4);
    expect(model.durabilityAt(0, 0, 0), 0);
    expect(model.durabilityAt(-1, 0, 0), 0);
    expect(model.setDurability(0, 0, 0, 2), isFalse);
    model.setBlock(0, 0, 0, red);
    expect(model.durabilityAt(0, 0, 0), 1);
    expect(model.durabilityOverrides, isEmpty);
    expect(model.setDurability(0, 0, 0, 1), isFalse);
    model.setBlock(0, 0, 0, 0);
    expect(model.durabilityAt(0, 0, 0), 0);
  });

  test('metadata edits preserve geometry revisions and snapshots', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4);
    model.setBlock(0, 0, 0, red, durability: 5);
    final geometry = model.revision;
    final chunk = model.chunkRevision((x: 0, y: 0, z: 0));
    final durability = model.durabilityRevision;
    final snapshot = model.durabilityOverrides;
    expect(identical(snapshot, model.durabilityOverrides), isTrue);
    expect(model.setBlock(0, 0, 0, red, durability: 4), isTrue);
    expect(model.revision, geometry);
    expect(model.chunkRevision((x: 0, y: 0, z: 0)), chunk);
    expect(model.durabilityRevision, durability + 1);
    expect(snapshot[(x: 0, y: 0, z: 0)], 5);
    expect(() => snapshot.clear(), throwsUnsupportedError);
    expect(model.setDurability(0, 0, 0, 1), isTrue);
    expect(model.durabilityOverrides, isEmpty);
  });

  test('repaint preserves durability and erase resets it', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4);
    model.setBlock(1, 1, 1, red, durability: 9);
    model.setBlock(1, 1, 1, blue);
    expect(model.durabilityAt(1, 1, 1), 9);
    expect(model.setBlock(1, 1, 1, blue), isFalse);
    model.setBlock(1, 1, 1, 0);
    expect(model.durabilityOverrides, isEmpty);
    model.setBlock(1, 1, 1, red);
    expect(model.durabilityAt(1, 1, 1), 1);
  });

  test('shrink prunes overrides and clear releases metadata', () {
    final model = VoxelModel(width: 32, height: 4, depth: 4);
    model.setBlock(0, 0, 0, red, durability: 2);
    model.setBlock(3, 0, 0, red, durability: 3);
    model.setBlock(31, 0, 0, red, durability: 4);
    model.resize(width: 2, height: 4, depth: 4);
    expect(model.durabilityOverrides, {(x: 0, y: 0, z: 0): 2});
    model.resize(width: 32, height: 4, depth: 4);
    model.setBlock(31, 0, 0, red);
    expect(model.durabilityAt(31, 0, 0), 1);
    model.clear();
    expect(model.durabilityOverrides, isEmpty);
    expect(model.durabilityAt(0, 0, 0), 0);
  });

  test('durability validates positive uint32 values before mutation', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4);
    for (final value in [0, -1, VoxelModel.maxDurability + 1]) {
      expect(() => model.setDurability(0, 0, 0, value), throwsRangeError);
      expect(() => model.setBlock(0, 0, 0, red, durability: value), throwsRangeError);
    }
    expect(model.blockCount, 0);
    model.setBlock(0, 0, 0, red, durability: VoxelModel.maxDurability);
    expect(model.durabilityAt(0, 0, 0), VoxelModel.maxDurability);
  });
}
