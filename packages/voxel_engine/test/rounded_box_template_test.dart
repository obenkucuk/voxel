import 'dart:io';

import 'package:voxel_engine/src/shape/rounded_box_template.dart';
import 'package:test/test.dart';

void main() {
  // Frozen pre-indexing triangle soup, in native float32 byte order on the
  // little-endian platforms supported by the app. This is independent of the
  // template generator so ordering and numerical regressions cannot self-pass.
  final referenceBytes = File('test/fixtures/rounded_box_expanded.bin').readAsBytesSync();
  final reference = referenceBytes.buffer.asFloat32List(referenceBytes.offsetInBytes, referenceBytes.length ~/ 4);

  test('indexed triangles exactly preserve every original float32 bit', () {
    final template = roundedBoxTemplate;
    expect(template.vertices.length ~/ 6, 84);
    expect(template.indices.length, 276);
    expect(reference.length, 276 * 6);
    final actualBits = template.vertices.buffer.asUint32List();
    final expectedBits = reference.buffer.asUint32List(reference.offsetInBytes, reference.length);
    for (var corner = 0; corner < template.indices.length; corner++) {
      final index = template.indices[corner];
      expect(index, lessThan(84));
      for (var component = 0; component < 6; component++) {
        expect(
          actualBits[index * 6 + component],
          expectedBits[corner * 6 + component],
          reason: 'triangle corner $corner, component $component',
        );
      }
    }
  });

  test('indexed positions preserve radius extremes and connector face prefix', () {
    final template = roundedBoxTemplate;
    for (final radius in [0.0, 1e-12, .025, .25, .499999, .5]) {
      for (var corner = 0; corner < template.indices.length; corner++) {
        final offset = template.indices[corner] * 6;
        for (var axis = 0; axis < 3; axis++) {
          final position =
              template.vertices[offset + axis] * (.5 - radius) + template.vertices[offset + 3 + axis] * radius;
          final original = reference[corner * 6 + axis] * (.5 - radius) + reference[corner * 6 + 3 + axis] * radius;
          expect(position, original);
          expect(position.abs(), lessThanOrEqualTo(.500001));
          if (corner < 36) {
            final faceAxis = corner ~/ 12;
            if (axis == faceAxis) {
              expect(position.abs(), .5);
            } else {
              expect(position.abs(), .5 - radius);
            }
          }
        }
      }
    }
  });
}
