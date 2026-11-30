import 'dart:math' as math;

import 'package:voxel_engine/src/core/voxel_chunk.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/spatial/voxel_raycast.dart';
import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'fixtures/ordered_cell_hit_oracle.dart';

const color = 0xFFFFFFFF;

VoxelHit? cast(
  VoxelModel model,
  vm.Vector3 origin,
  vm.Vector3 direction, {
  VoxelModel? overlay,
  double maxDistance = double.infinity,
}) => raycastVoxels(
  model,
  origin.x,
  origin.y,
  origin.z,
  direction.x,
  direction.y,
  direction.z,
  overlay: overlay,
  maxDistance: maxDistance,
  boundaryPolicy: VoxelRayBoundaryPolicy.orderedTouches,
);

final class CountedModel extends VoxelModel {
  CountedModel({required super.width, required super.height, required super.depth});

  int reads = 0;

  @override
  VoxelChunkReader? chunkAt(int cx, int cy, int cz) {
    reads++;
    return super.chunkAt(cx, cy, cz);
  }
}

void main() {
  test('default skips corner-only cells while ordered visits Z Y X', () {
    final model = VoxelModel(width: 3, height: 3, depth: 3)
      ..setBlock(0, 0, 1, color)
      ..setBlock(0, 1, 1, color)
      ..setBlock(1, 1, 1, color);
    expect(raycastVoxels(model, .5, .5, .5, 1, 1, 1)?.cell, (x: 1, y: 1, z: 1));
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1))?.cell, (x: 0, y: 0, z: 1));
    model.setBlock(0, 0, 1, 0);
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1))?.cell, (x: 0, y: 1, z: 1));
    model.setBlock(0, 1, 1, 0);
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1))?.cell, (x: 1, y: 1, z: 1));
  });

  test('negative steps and a two-axis tie preserve the same axis order', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4)
      ..setBlock(2, 2, 1, color)
      ..setBlock(0, 1, 0, color);
    final negative = cast(model, vm.Vector3.all(2.5), vm.Vector3.all(-1));
    expect(negative?.cell, (x: 2, y: 2, z: 1));
    expect(negative?.normal, (x: 0, y: 0, z: 1));
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3(1, 1, 0))?.cell, (x: 0, y: 1, z: 0));
  });

  test('empty chunk skips retain intermediate cells at tied chunk corners', () {
    final model = VoxelModel(width: 48, height: 48, depth: 48);
    const sequence = [(x: 15, y: 15, z: 16), (x: 15, y: 16, z: 16), (x: 16, y: 16, z: 16)];
    for (final cell in sequence) {
      model.setBlock(cell.x, cell.y, cell.z, color);
    }
    for (final expected in sequence) {
      expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1))?.cell, expected);
      model.setBlock(expected.x, expected.y, expected.z, 0);
    }
    model.setBlock(32, 32, 31, color);
    expect(cast(model, vm.Vector3.all(47.5), vm.Vector3.all(-1))?.cell, (x: 32, y: 32, z: 31));
  });

  test('an interior Z tie precedes exiting an empty chunk through Y', () {
    final model = VoxelModel(width: 1, height: 64, depth: 48)
      ..setBlock(0, 47, 1, color)
      ..setBlock(0, 47, 2, color);
    expect(cast(model, vm.Vector3(.5, 53.5, -3.5), vm.Vector3(0, -1, 1))?.cell, (x: 0, y: 47, z: 2));
  });

  test('a union ray resolves corner precedence before overlay priority', () {
    final model = VoxelModel(width: 3, height: 3, depth: 3)..setBlock(0, 0, 1, color);
    final overlay = VoxelModel(width: 3, height: 3, depth: 3)
      ..setBlock(0, 1, 1, color)
      ..setBlock(1, 1, 1, color);
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1), overlay: overlay)?.cell, (x: 0, y: 0, z: 1));
    model.setBlock(0, 0, 1, 0);
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1), overlay: overlay)?.cell, (x: 0, y: 1, z: 1));
    expect(raycastVoxels(model, .5, .5, .5, 1, 1, 1, overlay: overlay)?.cell, (x: 1, y: 1, z: 1));
  });

  test('near ties remain distinct and the finite ray limit is respected', () {
    final model = VoxelModel(width: 4, height: 4, depth: 4)
      ..setBlock(0, 0, 1, color)
      ..setBlock(1, 0, 0, color)
      ..setBlock(1, 1, 1, color);
    expect(
      raycastVoxels(model, .5, .5, .5, 1 + 1e-9, 1, 1, boundaryPolicy: VoxelRayBoundaryPolicy.orderedTouches)?.cell,
      (x: 1, y: 0, z: 0),
    );
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1), maxDistance: .49), isNull);
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.all(1), maxDistance: .5)?.cell, (x: 0, y: 0, z: 1));
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3.zero()), isNull);
  });

  test('ordered union traversal skips absent chunks and caches their readers', () {
    final model = CountedModel(width: 4096, height: 1, depth: 1);
    final overlay = CountedModel(width: 4096, height: 1, depth: 1)..setBlock(4095, 0, 0, color);
    expect(cast(model, vm.Vector3.all(.5), vm.Vector3(1, 0, 0), overlay: overlay)?.cell, (x: 4095, y: 0, z: 0));
    expect(model.reads, 256);
    expect(overlay.reads, 256);
  });

  test('sparse chunk traversal matches scalar cell traversal over seeded rays', () {
    final random = math.Random(618);
    final model = VoxelModel(width: 64, height: 64, depth: 64);
    final overlay = VoxelModel(width: 64, height: 64, depth: 64);
    const chunks = [(x: 1, y: 1, z: 1), (x: 3, y: 0, z: 2), (x: 0, y: 3, z: 1)];
    for (var i = 0; i < 900; i++) {
      final chunk = chunks[i % chunks.length];
      final x = chunk.x * 16 + random.nextInt(16);
      final y = chunk.y * 16 + random.nextInt(16);
      final z = chunk.z * 16 + random.nextInt(16);
      (i.isEven ? model : overlay).setBlock(x, y, z, color);
    }
    for (var i = 0; i < 2000; i++) {
      final origin = vm.Vector3(
        random.nextInt(100) - 18 + .5,
        random.nextInt(100) - 18 + .5,
        random.nextInt(100) - 18 + .5,
      );
      final direction = i.isEven
          ? vm.Vector3((i % 3 - 1).toDouble(), ((i ~/ 3) % 3 - 1).toDouble(), ((i ~/ 9) % 3 - 1).toDouble())
          : vm.Vector3(random.nextDouble() * 2 - 1, random.nextDouble() * 2 - 1, random.nextDouble() * 2 - 1);
      final limit = i % 5 == 0 ? 40.0 : double.infinity;
      expect(
        cast(model, origin, direction, overlay: overlay, maxDistance: limit)?.cell,
        orderedCellHit(model, origin, direction, overlay: overlay, maxDistance: limit),
        reason: 'ray $i: $origin / $direction',
      );
    }
  });
}
