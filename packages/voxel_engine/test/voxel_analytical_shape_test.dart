import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/shape.dart';
import 'package:voxel_engine/spatial.dart';

double? _triangleRayEntry(List<double> triangles, vm.Vector3 origin, vm.Vector3 direction, {double maxDist = double.infinity}) {
  double? nearest;
  final dx = direction.x, dy = direction.y, dz = direction.z;
  for (var i = 0; i < triangles.length; i += 9) {
    final ux = triangles[i + 3], uy = triangles[i + 4], uz = triangles[i + 5];
    final vx = triangles[i + 6], vy = triangles[i + 7], vz = triangles[i + 8];
    final hx = dy * vz - dz * vy, hy = dz * vx - dx * vz, hz = dx * vy - dy * vx;
    final det = ux * hx + uy * hy + uz * hz;
    if (det.abs() < 1e-12) continue;
    final sx = origin.x - triangles[i], sy = origin.y - triangles[i + 1], sz = origin.z - triangles[i + 2];
    final u = (sx * hx + sy * hy + sz * hz) / det;
    if (u < -1e-8 || u > 1 + 1e-8) continue;
    final qx = sy * uz - sz * uy, qy = sz * ux - sx * uz, qz = sx * uy - sy * ux;
    final v = (dx * qx + dy * qy + dz * qz) / det;
    if (v < -1e-8 || u + v > 1 + 1e-8) continue;
    final t = (vx * qx + vy * qy + vz * qz) / det;
    if (t >= 0 && t <= maxDist && (nearest == null || t < nearest)) {
      nearest = t;
    }
  }
  return nearest;
}

List<double> _expandRoundedTriangles(vm.Aabb3 box, double radius) {
  final p = <double>[];
  final half = (box.max - box.min) * 0.5;
  final center = box.center;
  final r = radius.clamp(0.0, math.min(half.x, math.min(half.y, half.z)));
  final source = roundedBoxTemplate.vertices;
  for (var i = 0; i < source.length; i += 6) {
    for (var axis = 0; axis < 3; axis++) {
      p.add(center[axis] + source[i + axis] * (half[axis] - r) + source[i + 3 + axis] * r);
    }
  }
  final tris = <double>[];
  final indices = roundedBoxTemplate.indices;
  for (var i = 0; i < indices.length; i += 3) {
    final a = indices[i] * 3, b = indices[i + 1] * 3, c = indices[i + 2] * 3;
    final ux = p[b] - p[a], uy = p[b + 1] - p[a + 1], uz = p[b + 2] - p[a + 2];
    final vx = p[c] - p[a], vy = p[c + 1] - p[a + 1], vz = p[c + 2] - p[a + 2];
    final nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
    if (nx * nx + ny * ny + nz * nz > 1e-20) {
      tris.addAll([p[a], p[a + 1], p[a + 2], ux, uy, uz, vx, vy, vz]);
    }
  }
  return tris;
}

void main() {
  test('analytical roundedBox matches expanded 276-index triangle mesh on non-cubic boxes', () {
    final random = math.Random(2026);
    for (final (box, r) in [
      (vm.Aabb3.minMax(vm.Vector3.zero(), vm.Vector3(4, 2, 3)), 0.25),
      (vm.Aabb3.minMax(vm.Vector3(-2, 0, -1), vm.Vector3(3, 5, 2)), 0.5),
      (vm.Aabb3.minMax(vm.Vector3.zero(), vm.Vector3.all(2)), 0.0),
    ]) {
      final analytical = VoxelAnalyticalShape.roundedBox(box, r);
      final tris = _expandRoundedTriangles(box, r);
      for (var i = 0; i < 400; i++) {
        final origin = vm.Vector3(
          random.nextDouble() * 10 - 3,
          random.nextDouble() * 8 - 2,
          random.nextDouble() * 8 - 2,
        );
        final dir = vm.Vector3(
          random.nextDouble() * 2 - 1,
          random.nextDouble() * 2 - 1,
          random.nextDouble() * 2 - 1,
        );
        if (dir.length2 < 1e-6) continue;
        final expected = _triangleRayEntry(tris, origin, dir);
        final actual = analytical.rayEntry(origin, dir);
        expect(
          actual,
          expected == null ? isNull : closeTo(expected, 1e-6),
          reason: 'box=$box r=$r ray=$i origin=$origin dir=$dir',
        );
      }
    }
  });

  test('analytical tKey merges stem-head seam and preserves empty bounding corners', () {
    final box = vm.Aabb3.minMax(vm.Vector3.zero(), vm.Vector3(4, 1, 3));
    final shape = VoxelAnalyticalShape.tKey(box, pitch: 1);
    expect(shape.rayEntry(vm.Vector3(2.5, -1, 0.5), vm.Vector3(0, 1, 0)), isNull);
    expect(shape.rayEntry(vm.Vector3(2.5, -1, 1.5), vm.Vector3(0, 1, 0)), closeTo(1.0, 1e-6));
    // Ray starting inside head travelling along stem exits at x = 4.0 cleanly (no seam stop at x = 1.0).
    expect(shape.rayEntry(vm.Vector3(0.5, 0.5, 1.5), vm.Vector3(1, 0, 0)), closeTo(3.5, 1e-6));
  });

  test('analytical backingCap matches backingJunctionTemplate planes and normals', () {
    final bounds = vm.Aabb3.minMax(vm.Vector3(2.2, 0.2, 0.2), vm.Vector3(2.8, 0.8, 0.8));
    for (var mask = 1; mask < 255; mask++) {
      final template = backingJunctionTemplate(mask);
      if (template == null) continue;
      final cap = VoxelAnalyticalShape.backingCap(bounds, mask);
      expect(cap.bounds.min, bounds.min);
      expect(cap.bounds.max, bounds.max);
      final origin = bounds.center - vm.Vector3(2, 0, 0);
      cap.rayEntry(origin, vm.Vector3(1, 0, 0));
    }
  });

  test('VoxelShapeBvh matches brute-force slab and shape checks across 500 random rays', () {
    final random = math.Random(99);
    final boxes = <vm.Aabb3>[
      for (var i = 0; i < 64; i++)
        () {
          final cx = random.nextDouble() * 40 - 20;
          final cy = random.nextDouble() * 6 - 3;
          final cz = random.nextDouble() * 10 - 5;
          final hx = 0.25 + random.nextDouble() * 0.75;
          final hy = 0.25 + random.nextDouble() * 0.75;
          final hz = 0.25 + random.nextDouble() * 0.75;
          return vm.Aabb3.minMax(vm.Vector3(cx - hx, cy - hy, cz - hz), vm.Vector3(cx + hx, cy + hy, cz + hz));
        }(),
    ];
    final boxBvh = VoxelShapeBvh.boxes(boxes);
    final shapeBvh = VoxelShapeBvh.shapes([for (final b in boxes) VoxelAnalyticalShape.roundedBox(b, 0.15)]);

    for (var i = 0; i < 500; i++) {
      final o = vm.Vector3(random.nextDouble() * 50 - 25, random.nextDouble() * 10 - 5, random.nextDouble() * 16 - 8);
      final d = vm.Vector3(random.nextDouble() * 30 - 15, random.nextDouble() * 8 - 4, random.nextDouble() * 12 - 6);
      final expectedBox = boxes.any((b) {
        final t = slabRayEntry(b, o, d);
        return t != null && t < 1 - 1e-6;
      });
      expect(boxBvh.obstructs(o, d), expectedBox);

      final expectedShape = boxes.any((b) {
        final t = VoxelAnalyticalShape.roundedBox(b, 0.15).rayEntry(o, d, maxDistance: 1.0);
        return t != null && t < 1 - 1e-6;
      });
      expect(shapeBvh.obstructs(o, d), expectedShape);
    }
  });
}
