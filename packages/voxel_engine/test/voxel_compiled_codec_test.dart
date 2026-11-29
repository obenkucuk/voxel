import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:voxel_engine/src/codec/vox_reader.dart';
import 'package:voxel_engine/src/codec/voxel_compiled_codec.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

import 'fixtures/vox_loading_fixtures.dart';

void expectSame(VoxelModel actual, VoxelModel expected) {
  expect((actual.width, actual.height, actual.depth), (expected.width, expected.height, expected.depth));
  expect(actual.blocks.toList(), expected.blocks.toList());
  expect(actual.chunkKeys.toList(), expected.chunkKeys.toList());
  expect(actual.blockCount, expected.blockCount);
  expect(actual.revision, expected.revision);
  expect(actual.durabilityRevision, expected.durabilityRevision);
  for (final key in expected.chunkKeys) {
    expect(actual.chunkRevision(key), expected.chunkRevision(key));
  }
}

({VoxelModel model, Uint8List bytes, String digest}) compile(Uint8List input) {
  late List<ChunkKey> order;
  final model = readVox(input, onChunkInsertionOrder: (keys) => order = keys);
  final digest = sha256.convert(input).toString();
  return (
    model: model,
    digest: digest,
    bytes: VoxelCompiledCodec.encode(model, insertionOrder: order, sourceSha256: digest),
  );
}

void main() {
  test('empty object-only board round-trips and rejects inconsistent headers', () {
    final model = VoxelModel(width: 16, height: 16, depth: 16);
    final digest = sha256.convert(const <int>[]).toString();
    final bytes = VoxelCompiledCodec.encode(model, insertionOrder: const [], sourceSha256: digest);
    VoxelModel decode(Uint8List data) => VoxelCompiledCodec.decode(data, expectedSourceSha256: digest);
    expectSame(decode(bytes), model);
    for (final offset in [20, 24, 28, 32]) {
      final malformed = Uint8List.fromList(bytes);
      ByteData.sublistView(malformed).setUint32(offset, 1, Endian.little);
      expect(() => decode(malformed), throwsFormatException);
    }
  });
  for (final fixture in voxLoadingFixtures(includeMalformed: false).entries) {
    test('compiled fixture ${fixture.key} preserves contents/order and owns buffers', () {
      final compiled = compile(fixture.value);
      final unaligned = Uint8List(compiled.bytes.length + 1)..setAll(1, compiled.bytes);
      final model = VoxelCompiledCodec.decode(
        Uint8List.sublistView(unaligned, 1),
        expectedSourceSha256: compiled.digest,
      );
      unaligned.fillRange(0, unaligned.length, 0);
      expectSame(model, compiled.model);
    });
  }
  test('compiled decoder rejects stale, truncated, duplicate and malformed data', () {
    final compiled = compile(voxLoadingFixtures()['sparse-order']!);
    VoxelModel decode(Uint8List bytes) => VoxelCompiledCodec.decode(bytes, expectedSourceSha256: compiled.digest);
    for (final length in [0, 4, 67, compiled.bytes.length - 1]) {
      expect(() => decode(Uint8List.sublistView(compiled.bytes, 0, length)), throwsFormatException);
    }
    for (final (offset, value) in [
      (0, 0),
      (4, 1),
      (8, 0),
      (20, 0),
      (24, 0),
      (68, 99999),
      (88, 99),
      (96, 4097),
      (100, 4096),
    ]) {
      final changed = Uint8List.fromList(compiled.bytes);
      ByteData.sublistView(changed).setUint32(offset, value, Endian.little);
      expect(() => decode(changed), throwsFormatException, reason: 'Offset $offset');
    }
    final duplicate = Uint8List.fromList(compiled.bytes);
    final data = ByteData.sublistView(duplicate);
    data.setUint32(108, data.getUint32(100, Endian.little), Endian.little);
    expect(() => decode(duplicate), throwsFormatException);
    expect(() => decode(Uint8List(compiled.bytes.length + 4)..setAll(0, compiled.bytes)), throwsFormatException);
    expect(() => VoxelCompiledCodec.decode(compiled.bytes, expectedSourceSha256: '0' * 64), throwsFormatException);
    expect(
      () => VoxelCompiledCodec.decodeGzip(Uint8List.fromList([1, 2, 3]), expectedSourceSha256: compiled.digest),
      throwsA(anything),
    );
    final badChecksum = Uint8List.fromList(gzip.encode(compiled.bytes));
    badChecksum[badChecksum.length - 8] ^= 1;
    expect(() => VoxelCompiledCodec.decodeGzip(badChecksum, expectedSourceSha256: compiled.digest), throwsA(anything));
  });
  test('palette indices, empty palette entry, duplicate chunks and bounds are validated', () {
    final compiled = compile(voxLoadingFixtures()['dense-reversed']!);
    final data = ByteData.sublistView(compiled.bytes);
    var record = 68;
    while (data.getUint32(record + 20, Endian.little) != 3) {
      record += 20 + data.getUint32(record + 16, Endian.little);
    }
    final aux = data.getUint32(record + 24, Endian.little);
    final badIndex = Uint8List.fromList(compiled.bytes)..[record + 32 + aux * 4] = 255;
    expect(() => VoxelCompiledCodec.decode(badIndex, expectedSourceSha256: compiled.digest), throwsFormatException);
    final badColor = Uint8List.fromList(compiled.bytes);
    ByteData.sublistView(badColor).setUint32(record + 36, 0, Endian.little);
    expect(() => VoxelCompiledCodec.decode(badColor, expectedSourceSha256: compiled.digest), throwsFormatException);
    final duplicate = Uint8List.fromList(compiled.bytes);
    final second = 68 + 20 + data.getUint32(84, Endian.little);
    duplicate.setRange(second, second + 12, compiled.bytes, 68);
    expect(() => VoxelCompiledCodec.decode(duplicate, expectedSourceSha256: compiled.digest), throwsFormatException);
    final bounds = Uint8List.fromList(compiled.bytes);
    ByteData.sublistView(bounds).setUint32(8, 1, Endian.little);
    expect(() => VoxelCompiledCodec.decode(bounds, expectedSourceSha256: compiled.digest), throwsFormatException);
  });
}
