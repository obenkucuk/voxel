import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/codec/voxel_snapshot_codec.dart';

void main() {
  for (final count in [0, 1, 128, 4096]) {
    test('portable chunk format round trips $count occupied cells', () {
      final original = VoxelChunk();
      for (var i = 0; i < count; i++) {
        original.set(i, 0xFF000000 | (i % 8));
      }
      final bytes = VoxelSnapshotCodec.encode(original);
      final restored = VoxelSnapshotCodec.decode(bytes);
      expect(restored.count, original.count);
      for (var i = 0; i < voxelChunkVolume; i++) {
        expect(restored.get(i), original.get(i));
      }
    });
  }
  test('uniform full chunk stays compact', () {
    final bytes = VoxelSnapshotCodec.encode(VoxelChunk.uniform(0xFFFFCC00));
    expect(bytes.length, 20);
    expect(VoxelSnapshotCodec.decode(bytes).get(4095), 0xFFFFCC00);
  });
  test('corrupt payloads and duplicate/out-of-range indices are rejected', () {
    final bytes = VoxelSnapshotCodec.encode(
      VoxelChunk()
        ..set(0, 0xFFFFFFFF)
        ..set(1, 0xFFFFFFFF),
    );
    expect(() => VoxelSnapshotCodec.decode(bytes.sublist(0, 5)), throwsFormatException);
    final malformed = Uint8List.fromList(bytes);
    ByteData.sublistView(malformed).setUint16(22, 0, Endian.little);
    expect(() => VoxelSnapshotCodec.decode(malformed), throwsFormatException);
  });
  test('fingerprint includes authored durability in stable coordinate order', () {
    final a = VoxelModel(width: 2, height: 1, depth: 1)
      ..setBlock(0, 0, 0, 0xFFFFFFFF)
      ..setBlock(1, 0, 0, 0xFFFFFFFF);
    final legacy = VoxelSnapshotCodec.fingerprint(a);
    expect(legacy, '6218780d97e428498beeb9805591bb2d9f10bd72ca98e21672575689734cf88c');
    a.setDurability(0, 0, 0, 1);
    expect(VoxelSnapshotCodec.fingerprint(a), legacy);
    a.setDurability(1, 0, 0, VoxelModel.maxDurability);
    a.setDurability(0, 0, 0, 3);
    final b = VoxelModel(width: 2, height: 1, depth: 1)
      ..setBlock(0, 0, 0, 0xFFFFFFFF)
      ..setBlock(1, 0, 0, 0xFFFFFFFF)
      ..setDurability(0, 0, 0, 3)
      ..setDurability(1, 0, 0, VoxelModel.maxDurability);
    expect(VoxelSnapshotCodec.fingerprint(a), VoxelSnapshotCodec.fingerprint(b));
    expect(VoxelSnapshotCodec.fingerprint(a), isNot(legacy));
    b.setDurability(0, 0, 0, 2);
    expect(VoxelSnapshotCodec.fingerprint(a), isNot(VoxelSnapshotCodec.fingerprint(b)));
    a.setDurability(0, 0, 0, 1);
    a.setDurability(1, 0, 0, 1);
    expect(VoxelSnapshotCodec.fingerprint(a), legacy);
  });
  test('fingerprint depends on contents, not insertion order or compaction', () {
    final a = VoxelModel(width: 32, height: 16, depth: 16)
      ..setBlock(0, 0, 0, 0xFFFF0000)
      ..setBlock(16, 0, 0, 0xFF0000FF);
    final b = VoxelModel(width: 32, height: 16, depth: 16)
      ..setBlock(16, 0, 0, 0xFF0000FF)
      ..setBlock(0, 0, 0, 0xFFFF0000);
    b.compact();
    expect(VoxelSnapshotCodec.fingerprint(a), VoxelSnapshotCodec.fingerprint(b));
    b.setBlock(0, 0, 0, 0xFFFFFFFF);
    expect(VoxelSnapshotCodec.fingerprint(a), isNot(VoxelSnapshotCodec.fingerprint(b)));
  });
}
