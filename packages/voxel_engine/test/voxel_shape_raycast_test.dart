import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/src/shape/rounded_box_surface.dart';
import 'package:voxel_engine/src/shape/rounded_box_template.dart';
import 'package:voxel_engine/src/shape/voxel_block_shape.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/spatial/voxel_ray_index.dart';
import 'package:voxel_engine/src/spatial/voxel_raycast.dart';
import 'package:voxel_engine/src/spatial/voxel_shape_raycast.dart';
import 'package:test/test.dart';

void main() {
  const rounded = VoxelBlockShape(cubeCornerRadius: 2.5);
  VoxelModel single() => VoxelModel(width: 1, height: 1, depth: 1)..setBlock(0, 0, 0, 0xFFFFFFFF);

  test('projected picking bounds follow edits, empty tiles and deep sparse models', () {
    const shape = VoxelBlockShape(cubeCornerRadius: .25);
    final model = VoxelModel(width: 320, height: 20, depth: 20);
    final index = VoxelRayIndex(model);
    VoxelCell? pick(bool reverse, {double maxDistance = double.infinity}) => raycastVoxelShape(
      model,
      shape,
      reverse ? shape.extent(model.width) + 1 : -1,
      shape.center(15),
      shape.center(16),
      reverse ? -1 : 1,
      0,
      0,
      maxDistance: maxDistance,
      index: index,
    )?.cell;
    for (final reverse in [false, true]) {
      expect(pick(reverse), isNull);
    }
    model.setBlock(160, 15, 16, 0xffffffff);
    for (final reverse in [false, true]) {
      expect(pick(reverse), (x: 160, y: 15, z: 16));
      expect(pick(reverse, maxDistance: 100), isNull);
    }
    model.setBlock(1, 15, 16, 0xffffffff);
    expect(pick(false), (x: 1, y: 15, z: 16));
    model.setBlock(160, 15, 16, 0);
    expect(pick(true), (x: 1, y: 15, z: 16));
  });

  test('occluder hints recheck edits, ray bounds and nearest picking', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 4, height: 1, depth: 1)
      ..setBlock(1, 0, 0, 0xffffffff)
      ..setBlock(3, 0, 0, 0xffffffff);
    final index = VoxelRayIndex(model);
    const hint = (x: 1, y: 0, z: 0);
    expect(raycastVoxelShape(model, shape, shape.center(1), .5, .5, 0, 0, 0, anyHit: true, occluderHint: hint), isNull);
    for (final limit in [0.0, .1, .25 - 1e-6, .25, .25 + 1e-10, 1.0, double.infinity]) {
      final expected = raycastVoxelShape(model, shape, -1, .5, .5, 8, 0, 0, maxDistance: limit);
      final actual = raycastVoxelShape(
        model,
        shape,
        -1,
        .5,
        .5,
        8,
        0,
        0,
        maxDistance: limit,
        index: index,
        anyHit: true,
        occluderHint: hint,
      );
      expect(actual != null, expected != null, reason: 'limit=$limit');
    }
    expect(raycastVoxelShape(model, shape, -1, .5, .5, 8, 0, 0, occluderHint: (x: 3, y: 0, z: 0))?.cell, hint);
    model.setBlock(1, 0, 0, 0);
    expect(raycastVoxelShape(model, shape, -1, .5, .5, 8, 0, 0, index: index, anyHit: true, occluderHint: hint)?.cell, (
      x: 3,
      y: 0,
      z: 0,
    ));
    model.clear();
    expect(
      raycastVoxelShape(model, shape, -1, .5, .5, 8, 0, 0, index: index, anyHit: true, occluderHint: hint),
      isNull,
    );
  });

  test('any-hit obstruction agrees with nearest hits across shape boundaries', () {
    final random = math.Random(91473);
    final model = VoxelModel(width: 35, height: 4, depth: 5);
    for (var x = 0; x < model.width; x++) {
      for (var y = 0; y < model.height; y++) {
        for (var z = 0; z < model.depth; z++) {
          if (random.nextDouble() < .6) {
            model.setBlock(x, y, z, 0xFFFFFFFF);
          }
        }
      }
    }
    final index = VoxelRayIndex(model);
    VoxelCell? hint;
    var hits = 0, misses = 0;
    for (final radius in [0.0, .25, 2.5]) {
      final shape = VoxelBlockShape(cubeCornerRadius: radius);
      for (var i = 0; i < 64; i++) {
        final origin = [
          for (final size in [model.width, model.height, model.depth])
            random.nextDouble() * (shape.extent(size) + 4) - 2,
        ];
        final direction = [for (var axis = 0; axis < 3; axis++) i % 4 == axis ? 0.0 : (random.nextDouble() - .5) * 20];
        for (final limit in [.1, .5, 1.0, double.infinity]) {
          VoxelHit? query({required bool anyHit, bool indexed = false, bool hinted = false}) => raycastVoxelShape(
            model,
            shape,
            origin[0],
            origin[1],
            origin[2],
            direction[0],
            direction[1],
            direction[2],
            maxDistance: limit,
            anyHit: anyHit,
            index: indexed ? index : null,
            occluderHint: hinted ? hint : null,
          );
          final nearest = query(anyHit: false);
          final obstruction = query(anyHit: true);
          expect(query(anyHit: false, indexed: true), nearest);
          expect(query(anyHit: false, indexed: true, hinted: true), nearest);
          expect(query(anyHit: true, indexed: true, hinted: true) != null, nearest != null);
          hint = obstruction?.cell ?? hint;
          expect(query(anyHit: true, indexed: true) != null, nearest != null);
          if (nearest == null) {
            misses++;
          } else {
            hits++;
          }
          expect(obstruction != null, nearest != null, reason: 'radius=$radius ray=$i maxDistance=$limit');
        }
      }
    }
    expect(hits, greaterThan(0));
    expect(misses, greaterThan(0));
  });

  test('zero radius retains sharp hits, including clipped corner rays', () {
    final model = single();
    for (final origin in [0.0, 0.05, 0.5, 0.95]) {
      expect(
        raycastVoxelShape(model, const VoxelBlockShape(), origin, origin, -1, 0, 0, 1),
        raycastVoxels(model, origin, origin, -1, 0, 0, 1),
      );
    }
    expect(raycastVoxelShape(model, rounded, 0.05, 0.05, -1, 0, 0, 1), isNull);
  });

  test('outgoing core faces do not create seam-span facade hits', () {
    final model = VoxelModel(width: 8, height: 1, depth: 1)
      ..setBlock(1, 0, 0, 0xFFFFFFFF)
      ..setBlock(6, 0, 0, 0xFFFFFFFF);
    for (final radius in [.25, 2.5]) {
      final shape = VoxelBlockShape(cubeCornerRadius: radius);
      final face = shape.boundary(3);
      expect(raycastVoxelShape(model, shape, face, .5, .5, 1, 0, 0, maxDistance: .1), isNull);
      expect(raycastVoxelShape(model, shape, face, .5, .5, 1, 0, 0)?.cell, (x: 6, y: 0, z: 0));
      expect(raycastVoxelShape(model, shape, face, -1, .5, 0, 1, 0), isNull);
    }
  });

  test('rounded corner entry follows the rendered triangular facet', () {
    final model = single();
    // The middle corner facet has x+y+z = sqrt(2)*r relative to
    // its inner-core corner. At x=y=.1, entry z=.55-sqrt(2)*.25.
    final entry = 1.55 - math.sqrt2 * .25;
    final sphericalEntry = 1.25 - math.sqrt(.25 * .25 - 2 * .15 * .15);
    // The ideal sphere bulges outside the rendered corner triangle.
    expect(raycastVoxelShape(model, rounded, .1, .1, -1, 0, 0, 1, maxDistance: (sphericalEntry + entry) / 2), isNull);
    expect(raycastVoxelShape(model, rounded, .1, .1, -1, 0, 0, 1, maxDistance: entry - 1e-6), isNull);
    expect(raycastVoxelShape(model, rounded, .1, .1, -1, 0, 0, 1, maxDistance: entry + 1e-6)?.cell, (x: 0, y: 0, z: 0));
    expect(raycastVoxelShape(model, rounded, .9, .9, 2, 0, 0, -1, maxDistance: entry - 1e-6), isNull);
    expect(raycastVoxelShape(model, rounded, .9, .9, 2, 0, 0, -1, maxDistance: entry + 1e-6)?.cell, (x: 0, y: 0, z: 0));
  });

  test('rounded edge, flat face and inside origins are intersected', () {
    final model = single();
    // The edge's first chord has outward plane z + (sqrt(2)-1)*x = r.
    final edgeEntry = 1 + .15 * (math.sqrt2 - 1);
    expect(raycastVoxelShape(model, rounded, .1, .5, -1, 0, 0, 1, maxDistance: edgeEntry - 1e-6), isNull);
    expect(raycastVoxelShape(model, rounded, .1, .5, -1, 0, 0, 1, maxDistance: edgeEntry + 1e-6)?.normal, (
      x: 0,
      y: 0,
      z: -1,
    ));
    expect(raycastVoxelShape(model, rounded, .5, .5, -1, 0, 0, 1, maxDistance: .999), isNull);
    expect(raycastVoxelShape(model, rounded, .5, .5, -1, 0, 0, 1, maxDistance: 1.001)?.normal, (x: 0, y: 0, z: -1));
    expect(raycastVoxelShape(model, rounded, .5, .5, .5, 1, 0, 0, maxDistance: .01), isNotNull);
    expect(raycastVoxelShape(model, rounded, .05, .05, .05, -1, 0, 0), isNull);
    // Starting in the clipped bounding-box corner can still enter later.
    expect(raycastVoxelShape(model, rounded, .1, .1, .01, 0, 0, 1), isNotNull);
  });

  test('rounded traversal skips empty chunks and respects later cube entries', () {
    final model = VoxelModel(width: 34, height: 1, depth: 1)..setBlock(33, 0, 0, 0xFFFFFFFF);
    expect(raycastVoxelShape(model, rounded, -1, .5, .5, 1, 0, 0, maxDistance: 33.99), isNull);
    expect(raycastVoxelShape(model, rounded, -1, .5, .5, 1, 0, 0, maxDistance: 34.01)?.cell, (x: 33, y: 0, z: 0));
    expect(raycastVoxelShape(model, rounded, 40, .5, .5, -1, 0, 0)?.cell, (x: 33, y: 0, z: 0));
  });

  test('roundedBoxSurface.intersectRay matches brute-force facet clipping across 2400 rays', () {
    final facets = <({double nx, double ny, double nz, double anchorDot, double radiusDot, int axis, int sign})>[];
    final vertices = roundedBoxTemplate.vertices;
    final indices = roundedBoxTemplate.indices;
    vm.Vector3 read(int index) => vm.Vector3(vertices[index], vertices[index + 1], vertices[index + 2]);
    for (var i = 0; i < indices.length; i += 3) {
      final aIndex = indices[i] * 6;
      final bIndex = indices[i + 1] * 6;
      final cIndex = indices[i + 2] * 6;
      final anchor = read(aIndex), outward = read(aIndex + 3);
      final a = (anchor + outward) * .25;
      final b = (read(bIndex) + read(bIndex + 3)) * .25;
      final c = (read(cIndex) + read(cIndex + 3)) * .25;
      final normal = (b - a).cross(c - a)..normalize();
      if (normal.dot(outward) < 0) normal.negate();
      final anchorDot = normal.dot(anchor);
      final radiusDot = normal.dot(outward);
      final duplicate = facets.any(
        (f) =>
            (vm.Vector3(f.nx, f.ny, f.nz) - normal).length2 < 1e-12 &&
            (f.anchorDot - anchorDot).abs() < 1e-6 &&
            (f.radiusDot - radiusDot).abs() < 1e-6,
      );
      if (!duplicate) {
        var majorAxis = 0;
        if (normal.y.abs() > normal.x.abs()) majorAxis = 1;
        if (normal.z.abs() > (majorAxis == 0 ? normal.x.abs() : normal.y.abs())) majorAxis = 2;
        final majorVal = majorAxis == 0 ? normal.x : (majorAxis == 1 ? normal.y : normal.z);
        facets.add((
          nx: normal.x,
          ny: normal.y,
          nz: normal.z,
          anchorDot: anchorDot,
          radiusDot: radiusDot,
          axis: majorAxis,
          sign: majorVal < 0 ? -1 : 1,
        ));
      }
    }

    ({int axis, int sign, double distance})? bruteIntersect(
      double x,
      double y,
      double z,
      double dx,
      double dy,
      double dz,
      double radius,
      double start,
      double end,
    ) {
      var enter = start, exit = end;
      var normalAxis = 1, normalSign = 1;
      final ox = x - .5, oy = y - .5, oz = z - .5;
      final core = .5 - radius - 1e-7 - start.abs() * 1e-11;
      final px = ox + dx * start, py = oy + dy * start, pz = oz + dz * start;
      final flatX = px.abs() + ox.abs() * 1e-14 < core;
      final flatY = py.abs() + oy.abs() * 1e-14 < core;
      final flatZ = pz.abs() + oz.abs() * 1e-14 < core;
      if (start <= end &&
          (flatX && flatY || (flatX || flatY) && flatZ) &&
          px.abs() <= .5 &&
          py.abs() <= .5 &&
          pz.abs() <= .5) {
        final axis = !flatX
            ? 0
            : !flatY
            ? 1
            : 2;
        final dir = axis == 0
            ? dx
            : axis == 1
            ? dy
            : dz;
        final origin = axis == 0
            ? ox
            : axis == 1
            ? oy
            : oz;
        if (dir.abs() >= 1e-12) {
          final sign = dir > 0 ? -1 : 1;
          final extent = (.5 - radius) + radius;
          final entry = (extent - sign * origin) / (sign * dir);
          final exitVal = (extent + sign * origin) / (-sign * dir);
          if (exitVal >= start) {
            if (entry == start) return (axis: axis, sign: sign, distance: start);
            if (entry < start) return (axis: 1, sign: 1, distance: start);
          }
        }
      }
      final halfCore = .5 - radius;
      for (final f in facets) {
        final denominator = f.nx * dx + f.ny * dy + f.nz * dz;
        final offset = f.anchorDot * halfCore + f.radiusDot * radius;
        final remaining = offset - f.nx * ox - f.ny * oy - f.nz * oz;
        if (denominator.abs() < 1e-12) {
          if (remaining < 0) return null;
          continue;
        }
        final crossing = remaining / denominator;
        if (denominator < 0) {
          if (crossing >= enter) {
            enter = crossing;
            normalAxis = f.axis;
            normalSign = f.sign;
          }
        } else {
          exit = math.min(exit, crossing);
        }
        if (enter > exit) return null;
      }
      return (axis: normalAxis, sign: normalSign, distance: enter);
    }

    final random = math.Random(20261130);
    var hits = 0, misses = 0;
    const radii = [0.025, 0.25, 0.45];
    for (var i = 0; i < 2400; i++) {
      final radius = radii[i % radii.length];
      late final double ox, oy, oz, dx, dy, dz, start, end;
      if (i % 4 == 0) {
        // Grazing corners and bevel edges.
        final sx = (i & 1) == 0 ? 0.05 : 0.95;
        final sy = (i & 2) == 0 ? 0.05 : 0.95;
        final sz = (i & 4) == 0 ? 0.05 : 0.95;
        final tx = sx + (random.nextDouble() - .5) * 0.12;
        final ty = sy + (random.nextDouble() - .5) * 0.12;
        final tz = sz + (random.nextDouble() - .5) * 0.12;
        ox = tx + (random.nextDouble() - .5) * 3.0;
        oy = ty + (random.nextDouble() - .5) * 3.0;
        oz = tz + (random.nextDouble() - .5) * 3.0;
        dx = tx - ox;
        dy = ty - oy;
        dz = tz - oz;
        start = 0.0;
        end = i % 8 == 0 ? double.infinity : 1.0 + random.nextDouble() * 2.0;
      } else {
        ox = random.nextDouble() * 3.0 - 1.0;
        oy = random.nextDouble() * 3.0 - 1.0;
        oz = random.nextDouble() * 3.0 - 1.0;
        dx = (i % 12 == 1 ? 0.0 : random.nextDouble() * 2.0 - 1.0);
        dy = (i % 12 == 2 ? 0.0 : random.nextDouble() * 2.0 - 1.0);
        dz = (i % 12 == 3 ? 0.0 : random.nextDouble() * 2.0 - 1.0);
        start = i % 5 == 0 ? random.nextDouble() * 0.5 : 0.0;
        end = i % 3 == 0 ? double.infinity : start + random.nextDouble() * 3.5;
      }
      final expected = bruteIntersect(ox, oy, oz, dx, dy, dz, radius, start, end);
      final actual = roundedBoxSurface.intersectRay(ox, oy, oz, dx, dy, dz, radius, start, end);
      if (expected == null) {
        misses++;
        expect(actual, isNull, reason: 'ray=$i');
      } else {
        hits++;
        expect(actual, isNotNull, reason: 'ray=$i');
        expect(actual!.axis, expected.axis, reason: 'ray=$i');
        expect(actual.sign, expected.sign, reason: 'ray=$i');
        expect(actual.distance, closeTo(expected.distance, 1e-12), reason: 'ray=$i');
      }
    }
    expect(hits, greaterThan(0));
    expect(misses, greaterThan(0));
  });
}
