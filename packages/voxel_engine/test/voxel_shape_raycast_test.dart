import 'dart:math' as math;

import 'package:voxel_engine/src/shape/voxel_block_shape.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/spatial/voxel_ray_index.dart';
import 'package:voxel_engine/src/spatial/voxel_raycast.dart';
import 'package:voxel_engine/src/spatial/voxel_shape_raycast.dart';
import 'package:test/test.dart';

class _NestedRayModel extends VoxelModel {
  _NestedRayModel() : super(width: 35, height: 2, depth: 1);

  void Function()? onRead;
  bool _reading = false;

  @override
  int colorAt(int x, int y, int z) {
    if (!_reading && onRead != null) {
      _reading = true;
      try {
        onRead!();
      } finally {
        _reading = false;
      }
    }
    return super.colorAt(x, y, z);
  }
}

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
    expect(raycastVoxelShape(model, shape, -1, .5, .5, 8, 0, 0, index: index, anyHit: true, occluderHint: hint), isNull);
  });

  test('empty backing regions retain positive-neighbor corner caps', () {
    for (final size in [2, 4, 8, 16, 32]) {
      for (final radius in [.25, 2.5, 5.0]) {
        final shape = VoxelBlockShape(cubeCornerRadius: radius);
        final last = size - 1;
        final model = VoxelModel(width: size + 2, height: size + 2, depth: size + 2)
          ..setBlock(size, last, last, 0xffffffff)
          ..setBlock(last, size, last, 0xffffffff)
          ..setBlock(last, last, size, 0xffffffff);
        final index = VoxelRayIndex(model);
        final seam = last + 1.0;
        final entry = seam - shape.backingInset / 3;
        expect(raycastVoxelShape(model, shape, -1, -1, -1, 1, 1, 1, maxDistance: entry + 1 - 1e-6, index: index), isNull);
        expect(raycastVoxelShape(model, shape, -1, -1, -1, 1, 1, 1, maxDistance: entry + 1 + 1e-6, index: index)?.cell, (
          x: size,
          y: last,
          z: last,
        ));
        final far = shape.extent(size + 2) + 1;
        expect(
          raycastVoxelShape(model, shape, far, far, far, -1, -1, -1, index: index),
          raycastVoxelShape(model, shape, far, far, far, -1, -1, -1),
        );
      }
    }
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
      for (final backing in [false, true]) {
        final shape = VoxelBlockShape(cubeCornerRadius: radius, seamBackingEnabled: backing);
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
            expect(
              obstruction != null,
              nearest != null,
              reason:
                  'radius=$radius backing=$backing '
                  'ray=$i maxDistance=$limit',
            );
          }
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

  test('recessed backing closes the four-way seam behind rounded facades', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 2, height: 2, depth: 1);
    for (var x = 0; x < 2; x++) {
      for (var y = 0; y < 2; y++) {
        model.setBlock(x, y, 0, 0xFFFFFFFF);
      }
    }
    final entry = 1 + shape.backingInset;
    expect(raycastVoxelShape(model, shape, 1.0, 1.0, -1, 0, 0, 1, maxDistance: entry - 1e-6), isNull);
    expect(raycastVoxelShape(model, shape, 1.0, 1.0, -1, 0, 0, 1, maxDistance: entry), (
      cell: (x: 0, y: 0, z: 0),
      normal: (x: 0, y: 0, z: -1),
    ));
    expect(raycastVoxelShape(model, shape, 1.0, 1.0, 2, 0, 0, -1), (cell: (x: 0, y: 0, z: 0), normal: (x: 0, y: 0, z: 1)));
    // A diagonal support pair closes only a finite seam-band membrane.
    model.setBlock(1, 0, 0, 0);
    model.setBlock(0, 1, 0, 0);
    expect(raycastVoxelShape(model, shape, 1.0, 1.0, -1, 0, 0, 1), isNotNull);
  });

  test('seam occlusion does not depend on the inner white block', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 2, height: 2, depth: 3);
    for (var x = 0; x < 2; x++) {
      for (var y = 0; y < 2; y++) {
        model.setBlock(x, y, 0, 0xFFFFC857);
      }
    }
    model.setBlock(1, 1, 2, 0xFFFFFFFF);
    VoxelHit? seamRay() => raycastVoxelShape(model, shape, .9, .9, -1, .1, .1, 1);
    expect(seamRay()?.cell, (x: 0, y: 0, z: 0));
    model.setBlock(1, 1, 2, 0);
    expect(seamRay()?.cell, (x: 0, y: 0, z: 0));
    // A full removed cube remains an actual opening, including its center.
    model.setBlock(0, 0, 0, 0);
    expect(raycastVoxelShape(model, shape, .5, .5, -1, 0, 0, 1), isNull);
    model.setBlock(0, 0, 2, 0xFFFFFFFF);
    expect(raycastVoxelShape(model, shape, .5, .5, -1, 0, 0, 1)?.cell, (x: 0, y: 0, z: 2));
  });

  test('two- and three-axis backing seams close within their support hull', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 2, height: 2, depth: 2);
    for (var x = 0; x < 2; x++) {
      for (var y = 0; y < 2; y++) {
        for (var z = 0; z < 2; z++) {
          model.setBlock(x, y, z, 0xFFFFFFFF);
        }
      }
    }
    const seam = 1.0;
    expect(raycastVoxelShape(model, shape, -1, seam, seam, 1, 0, 0)?.cell, (x: 0, y: 0, z: 0));
    expect(raycastVoxelShape(model, shape, seam, seam, seam, 1, 0, 0, maxDistance: 0)?.cell, (x: 0, y: 0, z: 0));
    // Partial support still closes its finite triangular wedge.
    model.setBlock(0, 1, 1, 0);
    model.setBlock(1, 1, 1, 0);
    expect(raycastVoxelShape(model, shape, -1, seam, seam, 1, 0, 0), isNotNull);
    // A point/line support cannot create a detached cap.
    for (var x = 0; x < 2; x++) {
      model.setBlock(x, 1, 0, 0);
      model.setBlock(x, 0, 1, 0);
    }
    expect(raycastVoxelShape(model, shape, -1, seam, seam, 1, 0, 0), isNull);
  });

  test('backing crosses chunk boundaries and skips intervening empty chunks', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    for (final start in [15, 32]) {
      final model = VoxelModel(width: 35, height: 2, depth: 1);
      for (var x = start; x <= start + 1; x++) {
        for (var y = 0; y < 2; y++) {
          model.setBlock(x, y, 0, 0xFFFFFFFF);
        }
      }
      final seam = start + 1.0;
      expect(raycastVoxelShape(model, shape, seam, 1.0, -1, 0, 0, 1)?.cell, (x: start, y: 0, z: 0));
      // This grazing line misses every facade and enters the backing from
      // either side of its grown seam, after traversing empty storage.
      expect(raycastVoxelShape(model, shape, -1, 1.0, .27, 1, 0, 0)?.cell, (x: start, y: 0, z: 0));
      expect(raycastVoxelShape(model, shape, 44, 1.0, .27, -1, 0, 0)?.cell, (x: start + 1, y: 0, z: 0));
    }
  });

  test('nearest facade retains picking ahead of a differently owned backing', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 2, height: 2, depth: 1);
    for (var x = 0; x < 2; x++) {
      for (var y = 0; y < 2; y++) {
        model.setBlock(x, y, 0, 0xFFFFFFFF);
      }
    }
    // Backing's enlarged x seam belongs to x=0, but the nearest facade is
    // already on x=1. Comparing only DDA visitation order would pick x=0.
    expect(raycastVoxelShape(model, shape, 1.2, .5, -1, 0, 0, 1)?.cell, (x: 1, y: 0, z: 0));
    expect(raycastVoxelShape(model, shape, 1.2, .5, 2, 0, 0, -1)?.cell, (x: 1, y: 0, z: 0));
  });

  test('partial junctions survive an absent lower chunk at three-axis corner', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 18, height: 18, depth: 18)
      ..setBlock(16, 15, 15, 0xFFFFFFFF)
      ..setBlock(15, 16, 15, 0xFFFFFFFF)
      ..setBlock(15, 15, 16, 0xFFFFFFFF);
    expect(model.hasChunk(VoxelModel.chunkOf(15, 15, 15)), isFalse);
    // The finite membrane x+y+z=1 in the normalized three-axis seam band
    // blocks this diagonal ray before it reaches any donor cube.
    const seam = 16.0;
    final delta = shape.backingInset / 3;
    final entry = seam - delta;
    expect(raycastVoxelShape(model, shape, -1, -1, -1, 1, 1, 1, maxDistance: entry + 1 - 1e-6), isNull);
    expect(raycastVoxelShape(model, shape, -1, -1, -1, 1, 1, 1, maxDistance: entry + 1 + 1e-6)?.cell, (
      x: 16,
      y: 15,
      z: 15,
    ));
    expect(raycastVoxelShape(model, shape, 30, 30, 30, -1, -1, -1)?.cell, (x: 16, y: 15, z: 15));
  });

  test('rounded traversal skips empty chunks and respects later cube entries', () {
    final model = VoxelModel(width: 34, height: 1, depth: 1)..setBlock(33, 0, 0, 0xFFFFFFFF);
    expect(raycastVoxelShape(model, rounded, -1, .5, .5, 1, 0, 0, maxDistance: 33.99), isNull);
    expect(raycastVoxelShape(model, rounded, -1, .5, .5, 1, 0, 0, maxDistance: 34.01)?.cell, (x: 33, y: 0, z: 0));
    expect(raycastVoxelShape(model, rounded, 40, .5, .5, -1, 0, 0)?.cell, (x: 33, y: 0, z: 0));
  });

  test('traversal scratch is isolated from nested rounded and backing rays', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = _NestedRayModel();
    for (var x = 32; x <= 33; x++) {
      for (var y = 0; y < 2; y++) {
        model.setBlock(x, y, 0, 0xFFFFFFFF);
      }
    }
    final outer = raycastVoxelShape(model, shape, -1, 1.0, .27, 1, 0, 0);
    final inner = raycastVoxelShape(model, shape, 44, .5, .5, -1, 0, 0);
    expect(outer?.cell, (x: 32, y: 0, z: 0));
    expect(inner?.cell, (x: 33, y: 0, z: 0));
    var nestedReads = 0;
    model.onRead = () {
      nestedReads++;
      expect(raycastVoxelShape(model, shape, 44, .5, .5, -1, 0, 0), inner);
    };
    expect(raycastVoxelShape(model, shape, -1, 1.0, .27, 1, 0, 0), outer);
    expect(nestedReads, greaterThan(0));
    expect(raycastVoxelShape(model, shape, -1, 1.0, .27, 1, 0, 0, maxDistance: 32 + 1 - 1e-6), isNull);
  });
}
