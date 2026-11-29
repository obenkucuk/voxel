import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/shape.dart';
import 'package:voxel_engine/spatial.dart';

void main() {
  test('VoxelShapeBvh matches brute-force rayEntry across shuffled X/Y/Z shapes and 300 rays', () {
    final random = math.Random(4242);
    // Build non-overlapping boxes across X, Y, Z, then shuffle to stress Quickselect partitioning.
    final boxes = <vm.Aabb3>[];
    for (var ix = 0; ix < 4; ix++) {
      for (var iy = 0; iy < 3; iy++) {
        for (var iz = 0; iz < 3; iz++) {
          final x0 = ix * 4.0 + 0.5;
          final y0 = iy * 4.0 + 0.5;
          final z0 = iz * 4.0 + 0.5;
          boxes.add(vm.Aabb3.minMax(vm.Vector3(x0, y0, z0), vm.Vector3(x0 + 1.5, y0 + 1.5, z0 + 1.5)));
        }
      }
    }
    boxes.shuffle(random);

    final shapes = <VoxelAnalyticalShape>[
      for (var i = 0; i < boxes.length; i++)
        switch (i % 3) {
          0 => VoxelAnalyticalShape.box(boxes[i]),
          1 => VoxelAnalyticalShape.roundedBox(boxes[i], 0.3),
          _ => () {
            final b = boxes[i];
            final midX = (b.min.x + b.max.x) * 0.5;
            final midZ = (b.min.z + b.max.z) * 0.5;
            return VoxelAnalyticalShape.boxes([
              vm.Aabb3.minMax(b.min.clone(), vm.Vector3(midX, b.max.y, b.max.z)),
              vm.Aabb3.minMax(vm.Vector3(midX, b.min.y, midZ), b.max.clone()),
            ]);
          }(),
        },
    ];

    final boxBvh = VoxelShapeBvh.boxes(boxes);
    final shapeBvh = VoxelShapeBvh.shapes(shapes);

    final rays = <(vm.Vector3 o, vm.Vector3 d, String kind)>[];
    for (var i = 0; i < 300; i++) {
      if (i < 60) {
        // Direct hits aiming through a shuffled box center.
        final b = boxes[i % boxes.length];
        final c = b.center;
        final o = vm.Vector3(c.x - 3.0 + random.nextDouble() * 0.4, c.y + random.nextDouble() * 0.4 - 0.2, c.z - 2.0);
        final d = (c - o) * 1.8;
        rays.add((o, d, 'hit'));
      } else if (i < 120) {
        // Corner bevel misses on roundedBox shapes (aimed near AABB corner outside chamfer).
        final roundedIndex = ((i - 60) % (boxes.length ~/ 3)) * 3 + 1;
        final b = boxes[roundedIndex];
        final target = vm.Vector3(b.min.x + 0.03, b.min.y + 0.03, b.min.z + 0.03);
        final o = target + vm.Vector3(-1.5, -1.5, 0.0);
        final d = (target - o) * 2.0;
        rays.add((o, d, 'bevel_miss'));
      } else if (i < 180) {
        // Axis-parallel rays (two zero direction components).
        final axis = i % 3;
        final b = boxes[i % boxes.length];
        final c = b.center;
        final o = vm.Vector3(c.x, c.y, c.z)..[axis] = -2.0;
        final d = vm.Vector3.zero()..[axis] = 24.0;
        rays.add((o, d, 'parallel'));
      } else if (i < 240) {
        // Inside-origin rays shooting outward past the shape boundary (exiting before t = 1 - 1e-6).
        final idx = i % shapes.length;
        final shape = shapes[idx];
        final c = shape.bounds.center;
        final o = idx % 3 == 2
            ? vm.Vector3(shape.bounds.min.x + 0.2, c.y, c.z)
            : c;
        final d = vm.Vector3(
          (random.nextDouble() * 2 - 1) * 4.0 + 3.0,
          (random.nextDouble() * 2 - 1) * 4.0,
          (random.nextDouble() * 2 - 1) * 4.0,
        );
        rays.add((o, d, 'inside_origin'));
      } else {
        // General pseudo-random rays across the scene.
        final o = vm.Vector3(
          random.nextDouble() * 20 - 2,
          random.nextDouble() * 16 - 2,
          random.nextDouble() * 16 - 2,
        );
        final d = vm.Vector3(
          random.nextDouble() * 20 - 10,
          random.nextDouble() * 16 - 8,
          random.nextDouble() * 16 - 8,
        );
        rays.add((o, d, 'random'));
      }
    }

    for (var i = 0; i < rays.length; i++) {
      final (o, d, kind) = rays[i];
      final expectedBox = boxes.any((b) {
        final t = slabRayEntry(b, o, d);
        return t != null && t < 1.0 - 1e-6;
      });
      expect(boxBvh.obstructs(o, d), expectedBox, reason: 'boxBvh ray=$i kind=$kind o=$o d=$d');

      final expectedShape = shapes.any((s) {
        final t = s.rayEntry(o, d, maxDistance: 1.0);
        return t != null && t < 1.0 - 1e-6;
      });
      expect(shapeBvh.obstructs(o, d), expectedShape, reason: 'shapeBvh ray=$i kind=$kind o=$o d=$d');
    }
  });

  test('VoxelShapeBvh handles degenerate identical-centroid boxes without hanging', () {
    final identical = List<vm.Aabb3>.generate(
      20,
      (_) => vm.Aabb3.minMax(vm.Vector3(1.0, 2.0, 3.0), vm.Vector3(3.0, 4.0, 5.0)),
    );
    final bvh = VoxelShapeBvh.boxes(identical);
    expect(bvh.obstructs(vm.Vector3(0.0, 3.0, 4.0), vm.Vector3(5.0, 0.0, 0.0)), isTrue);
    expect(bvh.obstructs(vm.Vector3(0.0, 3.0, 4.0), vm.Vector3(0.5, 0.0, 0.0)), isFalse);
    expect(bvh.obstructs(vm.Vector3(0.0, 10.0, 4.0), vm.Vector3(5.0, 0.0, 0.0)), isFalse);
  });
}
