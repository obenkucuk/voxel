import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/src/core/voxel_chunk.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/codec/voxel_snapshot_codec.dart';

void main() {
  for (final count in [0, 1, 128, 4095, 4096]) {
    test('portable chunk format round trips $count occupied cells', () {
      final original = VoxelChunk();
      for (var i = 0; i < count; i++) {
        original.set(i, 0xFF000000 | (i % 8));
      }
      final bytes = VoxelSnapshotCodec.encode(original);
      if (count == 4095) {
        expect(bytes.length, lessThan(5000));
        expect(ByteData.sublistView(bytes).getUint32(4, Endian.little), 3);
      }
      final restored = VoxelSnapshotCodec.decode(bytes);
      expect(restored.count, original.count);
      for (var i = 0; i < voxelChunkVolume; i++) {
        expect(restored.get(i), original.get(i));
      }
    });
  }
  test('mode 2 full chunk with 256 unique opaque colors round trips', () {
    final original = VoxelChunk();
    for (var i = 0; i < voxelChunkVolume; i++) {
      original.set(i, 0xFF000000 | ((i & 255) + 1));
    }
    final bytes = VoxelSnapshotCodec.encode(original);
    expect(ByteData.sublistView(bytes).getUint32(4, Endian.little), 2);
    expect(ByteData.sublistView(bytes).getUint32(12, Endian.little), 256);
    final restored = VoxelSnapshotCodec.decode(bytes);
    expect(restored.count, voxelChunkVolume);
    for (var i = 0; i < voxelChunkVolume; i++) {
      expect(restored.get(i), original.get(i));
    }
  });
  test('mode 3 partial paletted validation rejects invalid headers, duplicates, and count mismatches', () {
    final partial = VoxelChunk();
    for (var i = 0; i < 4095; i++) {
      partial.set(i, 0xFF000000 | ((i % 4) + 1));
    }
    final valid = VoxelSnapshotCodec.encode(partial);
    expect(ByteData.sublistView(valid).getUint32(4, Endian.little), 3);

    // Non-zero palette[0].
    final nonZeroAir = Uint8List.fromList(valid);
    ByteData.sublistView(nonZeroAir).setUint32(16, 0xFFFFFFFF, Endian.little);
    expect(() => VoxelSnapshotCodec.decode(nonZeroAir), throwsFormatException);

    // Duplicate color in palette[1..].
    final dupColor = Uint8List.fromList(valid);
    final data = ByteData.sublistView(dupColor);
    data.setUint32(24, data.getUint32(20, Endian.little), Endian.little);
    expect(() => VoxelSnapshotCodec.decode(dupColor), throwsFormatException);

    // Count mismatch.
    final badCount = Uint8List.fromList(valid);
    ByteData.sublistView(badCount).setUint32(8, 100, Endian.little);
    expect(() => VoxelSnapshotCodec.decode(badCount), throwsFormatException);

    // Out-of-range palette index.
    final badIndex = Uint8List.fromList(valid);
    badIndex[16 + 5 * 4] = 99;
    expect(() => VoxelSnapshotCodec.decode(badIndex), throwsFormatException);
  });
  test('VoxelChunk.fromBlockIds fast paths and lazy Uint32List palette rebuild on mutation', () {
    final emptyIds = Uint8List(voxelChunkVolume);
    final emptyChunk = VoxelChunk.fromBlockIds(emptyIds);
    expect(emptyChunk.storageMode, VoxelStorageMode.empty);
    expect(emptyChunk.count, 0);

    final uniformIds = Uint8List(voxelChunkVolume)..fillRange(0, voxelChunkVolume, 7);
    final uniformChunk = VoxelChunk.fromBlockIds(uniformIds);
    expect(uniformChunk.storageMode, VoxelStorageMode.uniform);
    expect(uniformChunk.count, voxelChunkVolume);
    expect(uniformChunk.get(123), 7);

    // Dense chunk with multiple block IDs -> palette storage with lazy _colorIndices.
    final mixedIds = Uint8List(voxelChunkVolume);
    for (var i = 0; i < 1000; i++) {
      mixedIds[i] = (i % 5) + 1;
    }
    final chunk = VoxelChunk.fromBlockIds(mixedIds);
    expect(chunk.storageMode, VoxelStorageMode.palette);
    expect(chunk.count, 1000);
    // Mutating triggers lazy _ensureColorIndices, slot freeing, reuse, and growth past 16.
    expect(chunk.set(0, 0), isTrue);
    for (var c = 100; c < 130; c++) {
      expect(chunk.set(1000 + c, c), isTrue);
    }
    expect(chunk.get(0), 0);
    expect(chunk.get(1100), 100);
    expect(chunk.get(1129), 129);
    chunk.compact();
    expect(chunk.storageMode, VoxelStorageMode.palette);
  });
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
