import 'dart:typed_data';

import 'package:voxel_engine/src/codec/vox_reader.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/codec/voxel_snapshot_codec.dart';
import 'package:test/test.dart';

import 'fixtures/vox_loading_fixtures.dart';

void main() {
  // Baseline imports before indexed construction (commit 1d219b0).
  const goldens = {
    'sparse-order': ('d148992334900795355f6ee2c7982eb59ad8dd1b01c92ab90990f3747365a3fa', 32, 32),
    'duplicate-alias-alpha': ('3fa9d7be3b902901e54cc47188edb1dc7f86f35e452d6b3063dae51380ba87ee', 2, 4),
    'dense-reversed': ('bdfe89760bbdfef71b8f34b0771002d096f32b45af23e2911e5b651e858e9284', 4096, 4096),
    'overlap-rotation-hidden': ('64ed847e7db08f738c4b519a1fbc6029d878db825195479e72014b5934c2b6a7', 3, 3),
    'transparent-out-of-size': ('35af63a436658d68c9f25a951b3c7ea0d9751b33442feed7868a6c0254a679af', 1, 1),
  };
  for (final entry in voxLoadingFixtures().entries) {
    test('VOX baseline contract: ${entry.key}', () {
      final golden = goldens[entry.key];
      if (golden == null) {
        expect(() => readVox(entry.value), throwsFormatException);
        return;
      }
      final input = Uint8List.fromList(entry.value);
      final model = readVox(input);
      expect(VoxelSnapshotCodec.fingerprint(model), golden.$1);
      expect(model.blockCount, golden.$2);
      expect(model.revision, golden.$3);
      expect(model.durabilityRevision, golden.$2);
      input.fillRange(0, input.length, 0);
      expect(VoxelSnapshotCodec.fingerprint(model), golden.$1);
    });
  }

  test('indexed construction preserves legacy cell/chunk traversal and revisions', () {
    final colors = [0, 0xffff0000, 0xff0000ff, 0x01ff0000, 0x0000ffff];
    final palette = VoxelPalette(colors);
    final writes = <(int, int, int, int)>[];
    for (var z = 63; z >= 0; z -= 5) {
      for (var x = 95; x >= 0; x -= 3) {
        writes.add((x, x % 32, z, x % 3 + 1));
      }
    }
    writes.addAll([(95, 31, 63, 1), (95, 31, 63, 2), (95, 31, 63, 3), (-1, 0, 0, 4)]);
    final legacy = VoxelModel(width: 96, height: 32, depth: 64);
    for (final (x, y, z, c) in writes) {
      if (palette[c] != 0) legacy.setBlock(x, y, z, palette[c]);
    }
    late VoxelIndexedWriter retained;
    final model = VoxelModel.fromIndexedVoxels(
      width: 96,
      height: 32,
      depth: 64,
      palette: palette,
      populate: (writer) {
        retained = writer;
        for (final (x, y, z, c) in writes) {
          writer.add(x, y, z, c);
        }
      },
    );
    legacy.compact();
    expect(model.blocks, legacy.blocks.toList());
    expect(model.chunkKeys, legacy.chunkKeys.toList());
    expect(model.revision, legacy.revision);
    expect(model.durabilityRevision, legacy.durabilityRevision);
    expect(() => retained.add(0, 0, 0, 1), throwsStateError);
    expect(model.durabilityOverrides, isEmpty);
    model.setBlock(95, 31, 63, 0xff00ff00, durability: 7);
    expect(legacy.colorAt(95, 31, 63), 0xffff0000);
    expect(model.durabilityAt(95, 31, 63), 7);
  });

  test('indexed chunk owns palette/index storage and supports later edits', () {
    final colors = [0, 0xffff0000, 0x01ff0000, 0xff0000ff, 0x0000ff00];
    final palette = VoxelPalette(colors);
    final input = Uint8List(voxelChunkVolume);
    for (var i = 0; i < 100; i++) {
      input[i] = i % 3 + 1;
    }
    input[101] = 4;
    final chunk = VoxelChunk.fromIndexed(input, palette);
    expect(chunk.count, 100);
    expect(chunk.storageMode, VoxelStorageMode.palette);
    expect(chunk.get(101), 0);
    input.fillRange(0, input.length, 0);
    colors[1] = 0;
    expect(chunk.get(0), 0xffff0000);
    expect(palette[1], 0xffff0000);
    for (var i = 0; i < 120; i++) {
      chunk.set(i, i.isEven ? 0xff00ff00 : 0);
    }
    chunk.compact();
    expect(chunk.count, 60);
    expect(chunk.get(0), 0xff00ff00);
    expect(chunk.get(1), 0);
    final full = Uint8List(voxelChunkVolume)..fillRange(0, voxelChunkVolume, 1);
    expect(VoxelChunk.fromIndexed(full, palette).storageMode, VoxelStorageMode.uniform);
    expect(VoxelChunk.fromIndexed(Uint8List(voxelChunkVolume), palette).storageMode, VoxelStorageMode.empty);
  });

  test('indexed import validates input and closes its writer on failure', () {
    for (final colors in [
      <int>[],
      List<int>.filled(257, 0),
      [0xffff0000],
      [0, -1],
      [0, 0x100000000],
    ]) {
      expect(() => VoxelPalette(colors), throwsArgumentError);
    }
    final palette = VoxelPalette([0, 0xffff0000]);
    expect(() => VoxelChunk.fromIndexed(Uint8List(1), palette), throwsArgumentError);
    final bad = Uint8List(voxelChunkVolume)..[0] = 2;
    expect(() => VoxelChunk.fromIndexed(bad, palette), throwsRangeError);
    late VoxelIndexedWriter retained;
    expect(
      () => VoxelModel.fromIndexedVoxels(
        width: 1,
        height: 1,
        depth: 1,
        palette: palette,
        populate: (writer) {
          retained = writer;
          writer.add(1, 0, 0, 1);
        },
      ),
      throwsRangeError,
    );
    expect(() => retained.add(0, 0, 0, 1), throwsStateError);
    expect(
      () => VoxelModel.fromIndexedVoxels(
        width: 0,
        height: 1,
        depth: 1,
        palette: palette,
        populate: (_) => fail('Invalid size must fail before population'),
      ),
      throwsArgumentError,
    );
  });
}
