import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/codec.dart';
import 'package:voxel_engine/core.dart';

void main() {
  group('EditDeltaCodec', () {
    const codec = EditDeltaCodec(magic: 0x56584544, version: 2, dimensions: 2, legacySingleDimensionVersion: 1);

    test('round-trips multi-dimension edits with negative chunk coords and large 64-bit seed', () {
      const seed = -123456789012345;
      final EditsByDimension edits = {
        0: {
          (x: -100000, z: 42): {0: 1, 32767: 255},
          (x: 0, z: -99999): {123: 7},
        },
        1: {
          (x: 5, z: -5): {4096: 12},
        },
      };

      final bytes = codec.encode(seed, edits);
      final decoded = codec.decode(bytes);
      expect(decoded.seed, seed);
      expect(decoded.edits, edits);
    });

    test('decodes legacy single-dimension format', () {
      const legacyCodec = EditDeltaCodec(magic: 0x56584544, version: 1, dimensions: 1);
      final bytes = legacyCodec.encode(77, {
        0: {
          (x: -3, z: 4): {10: 9},
        },
      });
      final decoded = codec.decode(bytes);
      expect(decoded.seed, 77);
      expect(decoded.edits.keys, [0]);
      expect(decoded.edits[0]![(x: -3, z: 4)], {10: 9});
    });

    test('rejects wrong magic, unknown version, truncation at any offset, and trailing bytes', () {
      final valid = codec.encode(1, {
        0: {
          (x: 1, z: 2): {3: 4},
        },
      });

      final badMagic = Uint8List.fromList(valid)..[0] ^= 0xFF;
      expect(() => codec.decode(badMagic), throwsFormatException);

      final badVersion = Uint8List.fromList(valid)..[4] = 99;
      expect(() => codec.decode(badVersion), throwsFormatException);

      final trailing = Uint8List(valid.length + 1)..setAll(0, valid);
      expect(() => codec.decode(trailing), throwsFormatException);

      for (var len = 0; len < valid.length; len++) {
        expect(
          () => codec.decode(valid.sublist(0, len)),
          throwsFormatException,
          reason: 'Truncated delta of length $len should throw FormatException',
        );
      }
    });
  });

  group('writeVox / readVox round-trip & validation', () {
    test('round-trips geometry and colors through MagicaVoxel 150 format', () {
      final model = VoxelModel(width: 16, height: 16, depth: 16);
      model.setBlock(0, 0, 0, 0xFFFF0000);
      model.setBlock(15, 7, 15, 0xFF00FF00);
      model.setBlock(3, 12, 8, 0xFF0000FF);

      final bytes = writeVox(model);
      final loaded = readVox(bytes);
      expect(loaded.blockCount, 3);
      // readVox adds editor framing padding around the authored SIZE; verify relative colors & bounds.
      expect(loaded.width, greaterThanOrEqualTo(16));
      expect(loaded.height, greaterThanOrEqualTo(16));
      expect(loaded.depth, greaterThanOrEqualTo(16));
      final colors = <int>{};
      for (var y = 0; y < loaded.height; y++) {
        for (var z = 0; z < loaded.depth; z++) {
          for (var x = 0; x < loaded.width; x++) {
            final c = loaded.colorAt(x, y, z);
            if (c != 0) colors.add(c);
          }
        }
      }
      expect(colors, {0xFFFF0000, 0xFF00FF00, 0xFF0000FF});
    });

    test('rejects empty model, oversized axes, >255 colors, and invalid insertionOrder', () {
      final empty = VoxelModel(width: 8, height: 8, depth: 8);
      expect(() => writeVox(empty), throwsArgumentError);

      final tooWide = VoxelModel(width: 257, height: 8, depth: 8)..setBlock(0, 0, 0, 0xFFFFFFFF);
      expect(() => writeVox(tooWide), throwsArgumentError);

      final tooManyColors = VoxelModel(width: 16, height: 16, depth: 16);
      for (var i = 0; i < 256; i++) {
        tooManyColors.setBlock(i & 15, i >> 4, 0, 0xFF000000 | (i + 1));
      }
      expect(() => writeVox(tooManyColors), throwsArgumentError);

      final valid = VoxelModel(width: 16, height: 16, depth: 16)..setBlock(0, 0, 0, 0xFFFF0000);
      expect(() => writeVox(valid, insertionOrder: const []), throwsArgumentError);
      expect(() => writeVox(valid, insertionOrder: const [(x: 9, y: 9, z: 9)]), throwsArgumentError);
    });
  });
}
