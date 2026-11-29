import 'dart:math' as math;
import 'dart:typed_data';

import 'package:voxel_engine/src/shape/voxel_backing_junction.dart';
import 'package:voxel_engine/src/shape/voxel_block_shape.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;

vm.Vector3 point(int id) => vm.Vector3((id & 1).toDouble(), ((id >> 1) & 1).toDouble(), ((id >> 2) & 1).toDouble());

double? triangleHit(vm.Vector3 origin, vm.Vector3 direction, BackingJunctionTriangle triangle) {
  final a = point(triangle.a), b = point(triangle.b), c = point(triangle.c);
  final e1 = b - a, e2 = c - a, p = direction.cross(e2);
  final determinant = e1.dot(p);
  if (determinant.abs() < 1e-10) return null;
  // Preserve doubles in the oracle: Vector3 subtraction stores float32 and
  // would round a fractional origin again before testing the same triangle.
  final t = [for (var axis = 0; axis < 3; axis++) origin[axis] - a[axis]];
  double dot(List<double> lhs, vm.Vector3 rhs) => lhs[0] * rhs.x + lhs[1] * rhs.y + lhs[2] * rhs.z;
  final u = dot(t, p) / determinant;
  if (u < -1e-9 || u > 1 + 1e-9) return null;
  final q = [t[1] * e1.z - t[2] * e1.y, t[2] * e1.x - t[0] * e1.z, t[0] * e1.y - t[1] * e1.x];
  final v = dot(q, direction) / determinant;
  if (v < -1e-9 || u + v > 1 + 1e-9) return null;
  final distance = dot(q, e2) / determinant;
  return distance >= 0 ? distance : null;
}

void main() {
  test('covered cap triangles have a solid convex neighbor across the face', () {
    final random = math.Random(4217);
    var removed = 0;
    for (var trial = 0; trial < 4000; trial++) {
      final sources = List<bool>.generate(64, (_) => random.nextBool());
      bool occupied(int x, int y, int z) => sources[x + y * 4 + z * 16];
      final q = [2 + random.nextInt(2), 2 + random.nextInt(2), 2 + random.nextInt(2)];
      final template = backingJunctionTemplate(backingJunctionMask(q[0], q[1], q[2], occupied));
      if (template == null) continue;
      for (final triangle in template.triangles) {
        if (!backingTriangleCovered(triangle, q[0], q[1], q[2], occupied)) {
          continue;
        }
        removed++;
        final points = [point(triangle.a), point(triangle.b), point(triangle.c)];
        final axis = List.generate(3, (i) => i).firstWhere((i) => points.every((p) => p[i] == points.first[i]));
        final side = points.first[axis].toInt();
        final adjacent = [...q];
        adjacent[axis] += side == 0 ? -1 : 1;
        final mask = backingJunctionMask(adjacent[0], adjacent[1], adjacent[2], occupied);
        final neighbor = backingJunctionTemplate(mask);
        if (mask == 255) continue;
        expect(neighbor, isNotNull);
        expect(neighbor!.isMembrane, isFalse);
        // Every shared facet vertex is inside the neighbor. The neighbor also
        // has positive volume extending beyond the shared face, so the face
        // is internal to the union. Test its halfspaces independently.
        for (final p in points) {
          p[axis] = 1.0 - side;
          for (final plane in neighbor.planes) {
            final n = plane.normal;
            expect(n[0] * p.x + n[1] * p.y + n[2] * p.z, lessThanOrEqualTo(plane.offset + 1e-9));
          }
        }
      }
    }
    expect(removed, greaterThan(1000));
  });

  test('all 256 hulls use only support vertices and close finite surfaces', () {
    final random = math.Random(927);
    for (var mask = 0; mask < 256; mask++) {
      final template = backingJunctionTemplate(mask);
      if (template == null) continue;
      expect(identical(template, backingJunctionTemplate(mask)), isTrue);
      final center = vm.Vector3.zero();
      var count = 0;
      for (var i = 0; i < 8; i++) {
        if (mask & (1 << i) == 0) continue;
        center.add(point(i));
        count++;
        for (final plane in template.planes) {
          final n = vm.Vector3.array(plane.normal);
          expect(n.dot(point(i)), lessThanOrEqualTo(plane.offset + 1e-9));
        }
      }
      center.scale(1 / count);
      final edges = <String, int>{};
      for (final triangle in template.triangles) {
        for (final vertex in [triangle.a, triangle.b, triangle.c]) {
          expect(mask & (1 << vertex), isNonZero);
        }
        final a = point(triangle.a), b = point(triangle.b), c = point(triangle.c);
        final normal = (b - a).cross(c - a);
        expect(normal.length2, greaterThan(0));
        if (!template.isMembrane) {
          expect(normal.dot(a - center), greaterThan(0));
        }
        for (final edge in [
          [triangle.a, triangle.b],
          [triangle.b, triangle.c],
          [triangle.c, triangle.a],
        ]) {
          edge.sort();
          edges.update(edge.join(','), (n) => n + 1, ifAbsent: () => 1);
        }
      }
      if (!template.isMembrane) {
        expect(edges.values, everyElement(2), reason: 'Closed hull mask $mask');
      }
      // Compare the convex CPU clip with the actual rendered finite triangles,
      // including both membrane sides, rather than another hull implementation.
      for (var ray = 0; ray < 12; ray++) {
        final axis = ray % 3;
        final origin = vm.Vector3(random.nextDouble(), random.nextDouble(), random.nextDouble());
        origin[axis] = ray.isEven ? -1 : 2;
        final direction = vm.Vector3.zero()..[axis] = ray.isEven ? 1 : -1;
        double? expected;
        for (final triangle in template.triangles) {
          final distance = triangleHit(origin, direction, triangle);
          if (distance != null && (expected == null || distance < expected)) {
            expected = distance;
          }
        }
        final actual = template.intersect([origin.x, origin.y, origin.z], [direction.x, direction.y, direction.z], 0, 5);
        if (expected == null) {
          expect(actual, isNull, reason: 'mask=$mask ray=$ray');
        } else {
          expect(actual?.distance, closeTo(expected, 1e-8), reason: 'mask=$mask ray=$ray');
        }
      }
    }
  });

  test('finite triangular membranes reject the unsupported fourth corner', () {
    // 100,010,011 lie on x+y=1. The fourth point 101 is outside this triangle.
    final template = backingJunctionTemplate((1 << 1) | (1 << 2) | (1 << 6))!;
    expect(template.isMembrane, isTrue);
    expect(template.intersect([1.5, .5, .2], [-1, 0, 0], 0, 5), isNotNull);
    expect(template.intersect([1.5, .1, .9], [-1, 0, 0], 0, 5), isNull);
    expect(template.intersect([-1, .5, .2], [1, 0, 0], 0, 5), isNotNull);
  });

  test('single and same-side supports never emit detached caps', () {
    for (var axis = 0; axis < 3; axis++) {
      for (var side = 0; side < 2; side++) {
        var mask = 0;
        for (var i = 0; i < 8; i++) {
          if (((i >> axis) & 1) == side) mask |= 1 << i;
          expect(backingJunctionTemplate(1 << i), isNull);
        }
        expect(backingJunctionTemplate(mask), isNull);
      }
    }
    expect(backingJunctionTemplate(0), isNull);
    expect(backingJunctionTemplate(255), isNull);
  });

  test('cap records preserve support triangles and shader mapped winding', () {
    final model = VoxelModel(width: 2, height: 1, depth: 2)
      ..setBlock(1, 0, 0, 0xFFFF0000)
      ..setBlock(0, 0, 1, 0xFF00FF00);
    final job = VoxelMeshJob(
      region: (x: 0, y: 0, z: 0),
      chunks: model.regionChunks((x: 0, y: 0, z: 0), 32),
      width: 2,
      height: 1,
      depth: 2,
      rounded: true,
    );
    final caps = meshVoxelRegion(job).where((p) => p.kind == VoxelMeshKind.backingCaps).toList();
    expect(caps, isNotEmpty);
    for (final radius in [.001, 2.5, 5.0]) {
      final shape = VoxelBlockShape(cubeCornerRadius: radius);
      for (final part in caps) {
        expect(part.triangleCount, part.count);
        expect(part.gpuBytes, part.count * 12);
        for (var i = 0; i < part.records.length; i += 3) {
          // Native float32 transfer cannot change any packed integer.
          final bytes = Float32List.fromList(part.records.sublist(i, i + 3));
          final code = bytes[0].toInt(), ids = bytes[1].toInt();
          final q = [code & 127, (code >> 7) & 127, (code >> 14) & 127];
          vm.Vector3 mapped(int id) => vm.Vector3(
            shape.backingBoundary(q[0] + (id & 1)),
            shape.backingBoundary(q[1] + ((id >> 1) & 1)),
            shape.backingBoundary(q[2] + ((id >> 2) & 1)),
          );
          final a = mapped(ids & 7), b = mapped((ids >> 3) & 7), c = mapped((ids >> 6) & 7);
          expect((b - a).cross(c - a).length2, greaterThan(0));
          expect(q.where((v) => v.isOdd).length, greaterThanOrEqualTo(2));
        }
      }
    }
  });
}
