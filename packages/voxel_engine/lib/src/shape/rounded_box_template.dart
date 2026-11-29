import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

/// Radius-independent rounded box: six flat faces, twelve two-segment edge
/// strips and eight four-triangle corner patches (92 triangles). A vertex is
/// anchor * (halfExtent - radius) + normal * radius. The same template drives
/// the resident voxel shader and flying cube mesh.
final roundedBoxTemplate = RoundedBoxTemplate._();

/// Radius-independent rounded box mesh template with deduplicated anchor-normal vertices.
final class RoundedBoxTemplate {
  factory RoundedBoxTemplate._() {
    final values = <double>[];
    void triangle(vm.Vector3 a, vm.Vector3 na, vm.Vector3 b, vm.Vector3 nb, vm.Vector3 c, vm.Vector3 nc) {
      vm.Vector3 position(vm.Vector3 anchor, vm.Vector3 normal) => anchor * 0.3 + normal * 0.2;
      if ((position(b, nb) - position(a, na)).cross(position(c, nc) - position(a, na)).dot(na + nb + nc) < 0) {
        final oldB = b, oldNb = nb;
        b = c;
        nb = nc;
        c = oldB;
        nc = oldNb;
      }
      for (final (anchor, normal) in [(a, na), (b, nb), (c, nc)]) {
        values.addAll([anchor.x, anchor.y, anchor.z, normal.x, normal.y, normal.z]);
      }
    }

    // Flat faces.
    for (var axis = 0; axis < 3; axis++) {
      final u = (axis + 1) % 3, v = (axis + 2) % 3;
      for (final sign in [-1.0, 1.0]) {
        final normal = vm.Vector3.zero()..[axis] = sign;
        final corners = <vm.Vector3>[];
        for (final (x, y) in [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)]) {
          corners.add(
            vm.Vector3.zero()
              ..[axis] = sign
              ..[u] = x
              ..[v] = y,
          );
        }
        triangle(corners[0], normal, corners[1], normal, corners[2], normal);
        triangle(corners[0], normal, corners[2], normal, corners[3], normal);
      }
    }
    // Edges run along axis, with a quarter-circle in the other two axes.
    for (var axis = 0; axis < 3; axis++) {
      final u = (axis + 1) % 3, v = (axis + 2) % 3;
      for (final su in [-1.0, 1.0]) {
        for (final sv in [-1.0, 1.0]) {
          final a = vm.Vector3.zero()
            ..[axis] = -1
            ..[u] = su
            ..[v] = sv;
          final b = a.clone()..[axis] = 1;
          for (var segment = 0; segment < 2; segment++) {
            vm.Vector3 normal(int i) => vm.Vector3.zero()
              ..[u] = su * math.cos(i * math.pi / 4)
              ..[v] = sv * math.sin(i * math.pi / 4);
            final n0 = normal(segment), n1 = normal(segment + 1);
            triangle(a, n0, b, n0, b, n1);
            triangle(a, n0, b, n1, a, n1);
          }
        }
      }
    }
    for (final x in [-1.0, 1.0]) {
      for (final y in [-1.0, 1.0]) {
        for (final z in [-1.0, 1.0]) {
          final a = vm.Vector3(x, y, z);
          final nx = vm.Vector3(x, 0, 0), ny = vm.Vector3(0, y, 0), nz = vm.Vector3(0, 0, z);
          final xy = (nx + ny).normalized(), xz = (nx + nz).normalized(), yz = (ny + nz).normalized();
          triangle(a, nx, a, xy, a, xz);
          triangle(a, ny, a, yz, a, xy);
          triangle(a, nz, a, xz, a, yz);
          triangle(a, xy, a, yz, a, xz);
        }
      }
    }
    // Deduplicate the uploaded float32 tuples exactly, including signed zero
    // and the tiny trigonometric components at edge endpoints. Keeping the
    // original index order preserves winding and the flat-face connector prefix.
    final expanded = Float32List.fromList(values);
    final bits = expanded.buffer.asUint32List();
    final unique = <(int, int, int, int, int, int), int>{};
    final compact = <double>[];
    final triangleIndices = <int>[];
    for (var i = 0; i < expanded.length; i += 6) {
      final key = (bits[i], bits[i + 1], bits[i + 2], bits[i + 3], bits[i + 4], bits[i + 5]);
      final index = unique.putIfAbsent(key, () {
        final index = compact.length ~/ 6;
        compact.addAll(expanded.getRange(i, i + 6));
        return index;
      });
      triangleIndices.add(index);
    }
    return RoundedBoxTemplate._raw(Float32List.fromList(compact), Uint16List.fromList(triangleIndices));
  }

  const RoundedBoxTemplate._raw(this.vertices, this.indices);

  /// Interleaved float32 vertex attributes `(anchorX, anchorY, anchorZ, normalX, normalY, normalZ)`.
  final Float32List vertices;

  /// Triangle vertex indices into [vertices].
  final Uint16List indices;
}
