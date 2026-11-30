import 'dart:convert';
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

    test('writeVox omits CUBE chunk, preserves extraChunks, and round-trips tight preserveModelBounds', () {
      final model = VoxelModel(width: 10, height: 8, depth: 6)
        ..setBlock(1, 2, 3, 0xFFFF1122)
        ..setBlock(8, 6, 4, 0xFF334455);
      final customPayload = Uint8List.fromList([1, 2, 3, 4, 5]);
      final bytes = writeVox(model, extraChunks: [(id: 'NOTE', content: customPayload)]);

      expect(latin1.decode(bytes).contains('CUBE'), isFalse);

      final scene = readVoxScene(bytes);
      expect(scene.customChunks, hasLength(1));
      expect(scene.customChunks.single.id, 'NOTE');
      expect(scene.customChunks.single.content, customPayload);
      expect(scene.customChunksById('NOTE').single, customPayload);

      final tightModel = readVox(bytes, framing: VoxFraming.tight, preserveModelBounds: true);
      expect(tightModel.width, 10);
      expect(tightModel.height, 8);
      expect(tightModel.depth, 6);
      expect(tightModel.colorAt(1, 2, 3), 0xFFFF1122);
      expect(tightModel.colorAt(8, 6, 4), 0xFF334455);

      expect(() => writeVox(model, extraChunks: [(id: 'BAD', content: Uint8List(0))]), throwsArgumentError);
      expect(() => writeVox(model, extraChunks: [(id: 'A\x00BC', content: Uint8List(0))]), throwsArgumentError);
    });

    test('writeVoxScene and readVoxScene round-trip multi-model PBR scene, layers, cameras, IMAP, and chunks', () {
      final palette = defaultVoxPalette();
      palette[1] = 0xFFFF0000;
      palette[2] = 0xFF00FF00;
      palette[3] = 0xFF0000FF;
      palette[4] = 0xFFFFFF00;

      final materials = List<VoxMaterial>.generate(256, VoxMaterial.diffuse);
      materials[1] = VoxMaterial.fromAttributes(1, {
        '_type': '_metal',
        '_weight': '0.9',
        '_rough': '0.25',
        '_sp': '0.8',
      });
      materials[2] = VoxMaterial.fromAttributes(2, {
        '_type': '_glass',
        '_weight': '0.8',
        '_rough': '0.05',
        '_ri': '0.52',
        '_trans': '0.75',
      });
      materials[3] = VoxMaterial.fromAttributes(3, {
        '_type': '_emit',
        '_weight': '1.0',
        '_emit': '0.8',
        '_flux': '2.0',
      });
      materials[4] = VoxMaterial.fromAttributes(4, {
        '_type': '_blend',
        '_weight': '1.0',
        '_rough': '0.3',
        '_metal': '0.5',
        '_trans': '0.2',
        '_emit': '0.4',
      });

      final indexMap = Uint8List.fromList(List<int>.generate(256, (i) => (255 - i) & 0xFF));
      final layers = <int, VoxLayer>{
        0: const VoxLayer(id: 0, name: 'visible', color: 0xFF102030),
        1: const VoxLayer(id: 1, name: 'hiddenLayer', hidden: true),
      };
      final cameras = [
        const VoxCamera(
          id: 0,
          mode: 'pers',
          focus: (x: 2.0, y: -3.0, z: 4.0),
          angleDegrees: (pitch: 30.0, yaw: 45.0, roll: 0.0),
          radius: 50.0,
          fov: 60.0,
        ),
        const VoxCamera(
          id: 1,
          mode: 'orth',
          focus: (x: 0.0, y: 0.0, z: 0.0),
          angleDegrees: (pitch: 15.0, yaw: 90.0, roll: 0.0),
          radius: 40.0,
          frustum: 0.5,
        ),
      ];
      final partA = encodeVoxModelPart(3, 4, 5, [(x: 0, y: 1, z: 2, colorIndex: 1), (x: 2, y: 3, z: 4, colorIndex: 2)]);
      final partB = encodeVoxModelPart(2, 2, 2, [(x: 1, y: 1, z: 1, colorIndex: 3), (x: 0, y: 0, z: 0, colorIndex: 4)]);
      final objects = [
        VoxSceneObject(
          model: 0,
          name: 'metalPart',
          layerId: 0,
          transform: VoxTransform(rotationByte: 17, translation: (4, -6, 8)),
          flip: 3,
        ),
        VoxSceneObject(
          model: 1,
          name: 'hiddenPart',
          layerId: 1,
          hidden: true,
          transform: VoxTransform(translation: (1, 2, 3)),
        ),
      ];
      final customPayload = Uint8List.fromList([9, 8, 7, 6]);
      final scene = VoxScene(
        models: [partA, partB],
        palette: palette,
        placements: const [],
        hiddenObjectNames: const ['hiddenPart'],
        hasSceneGraph: true,
        materials: materials,
        indexMap: indexMap,
        layers: layers,
        cameras: cameras,
        customChunks: [(id: 'XTRA', content: customPayload)],
        objects: objects,
      );

      final encoded = writeVoxScene(scene);
      final decoded = readVoxScene(encoded);

      expect(decoded.models, hasLength(2));
      expect(decoded.models[0].size, (3, 5, 4));
      expect(decoded.models[1].size, (2, 2, 2));
      expect(decoded.materials[1].type, VoxMaterialType.metal);
      expect(decoded.materials[1].effectiveMetallic, closeTo(0.9, 1e-6));
      expect(decoded.materials[1].roughness, closeTo(0.25, 1e-6));
      expect(decoded.materials[2].type, VoxMaterialType.glass);
      expect(decoded.materials[2].ior, closeTo(1.52, 1e-6));
      expect(decoded.materials[2].transparency, closeTo(0.6, 1e-6));
      final glass0996 = VoxMaterial.fromAttributes(5, {'_type': '_glass', '_ior': '0.3', '_ri': '1.3'});
      expect(glass0996.ior, closeTo(1.3, 1e-6));
      final synthesized = const VoxMaterial(id: 6, type: VoxMaterialType.glass, ior: 1.5).toAttributes();
      expect(double.parse(synthesized['_ior']!), closeTo(0.5, 1e-6));
      expect(double.parse(synthesized['_ri']!), closeTo(1.5, 1e-6));
      expect(decoded.materials[3].type, VoxMaterialType.emit);
      expect(decoded.materials[3].radiantFluxMultiplier, closeTo(100.0, 1e-6));
      expect(decoded.materials[3].lightEmission15, greaterThan(0));
      expect(decoded.materials[4].type, VoxMaterialType.blend);
      expect(decoded.materials[4].effectiveMetallic, closeTo(0.5, 1e-6));
      expect(decoded.indexMap, indexMap);
      expect(decoded.displayPaletteIndex(5), 250);
      expect(decoded.layers[0]?.id, 0);
      expect(decoded.layers[0]?.name, 'visible');
      expect(decoded.layers[0]?.hidden, isFalse);
      expect(decoded.layers[0]?.color, 0xFF102030);
      expect(decoded.layers[1]?.id, 1);
      expect(decoded.layers[1]?.name, 'hiddenLayer');
      expect(decoded.layers[1]?.hidden, isTrue);
      expect(decoded.cameras, hasLength(2));
      expect(decoded.cameras[0].id, 0);
      expect(decoded.cameras[0].mode, 'pers');
      expect(decoded.cameras[0].focus, cameras[0].focus);
      expect(decoded.cameras[0].angleDegrees, cameras[0].angleDegrees);
      expect(decoded.cameras[0].radius, 50.0);
      expect(decoded.cameras[0].fov, 60.0);
      expect(decoded.cameras[1].id, 1);
      expect(decoded.cameras[1].mode, 'orth');
      expect(decoded.cameras[1].frustum, 0.5);

      final redecoded = readVoxScene(writeVoxScene(decoded));
      expect(redecoded.layers, decoded.layers);
      expect(redecoded.cameras, decoded.cameras);
      expect(redecoded.materials[1], decoded.materials[1]);
      expect(decoded.customChunksById('XTRA').single, customPayload);
      expect(decoded.placements, hasLength(1));
      expect(decoded.placements.single.name, 'metalPart');
      expect(decoded.hiddenObjectNames, ['hiddenPart']);
      expect(decoded.objects, hasLength(2));
      expect(decoded.objects[0].flip, 3);
      expect(decoded.objects[0].transform, objects[0].transform);
      expect(decoded.objects[1].hidden, isTrue);

      final persPreset = decoded.cameras[0].toViewPreset(sceneCenter: (x: 1.0, y: 1.0, z: 1.0));
      expect(persPreset.targetOffset, (x: 1.0, y: 3.0, z: 2.0));
      expect(persPreset.fitToViewport, isTrue);
      final orthPreset = decoded.cameras[1].toViewPreset();
      expect(orthPreset.fitToViewport, isFalse);
      expect(orthPreset.verticalSpan, closeTo(40.0, 1e-6));

      final table = decoded.toBlockTable();
      expect(table.def(1).opaque, isTrue);
      expect(table.def(1).r, closeTo(1.0, 1e-5));
      expect(table.def(2).opaque, isFalse);
      expect(table.def(2).a, closeTo(0.4, 1e-6));
      expect(table.def(3).emission, greaterThan(0));
    });
  });
}
