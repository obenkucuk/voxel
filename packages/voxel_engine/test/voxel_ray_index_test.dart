import 'dart:math' as math;

import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/spatial/voxel_ray_index.dart';
import 'package:voxel_engine/src/shape/voxel_backing_junction.dart';
import 'package:test/test.dart';

void main() {
  test('cap candidates refresh after edits and packed corners match their sources', () {
    final model = VoxelModel(width: 32, height: 16, depth: 16)..setBlock(3, 3, 3, 0xffffffff);
    final index = VoxelRayIndex(model);
    expect(index.query().mayContainCap(8, 8, 8, 1), isFalse);
    // Two face-neighbors can support an edge cap in the empty center.
    model.setBlock(9, 8, 8, 0xffffffff);
    model.setBlock(8, 9, 8, 0xffffffff);
    final cursor = index.query();
    expect(cursor.mayContainCap(8, 8, 8, 1), isTrue);
    for (var qx = 15; qx <= 19; qx++) {
      for (var qy = 15; qy <= 19; qy++) {
        for (var qz = 15; qz <= 19; qz++) {
          final expected = backingJunctionMask(qx, qy, qz, (x, y, z) => model.colorAt(x, y, z) != 0);
          expect(cursor.localSupportMask(qx, qy, qz), expected);
        }
      }
    }
    expect(cursor.localSupportMask(31, 16, 16), isNull);
    model.setBlock(9, 8, 8, 0);
    expect(index.query().mayContainCap(8, 8, 8, 1), isFalse);
  });
  for (final direct in [false, true]) {
    test('packed hierarchy matches empty boxes with direct=$direct', () {
      final random = math.Random(73297);
      final model = VoxelModel(width: 16, height: 16, depth: 16);
      final cells = <VoxelCell>[];
      for (var y = 0; y < 16; y++) {
        for (var z = 0; z < 16; z++) {
          for (var x = 0; x < 16; x++) {
            if ((x < 8 && y >= 8 && z >= 8) || random.nextDouble() > .15) {
              continue;
            }
            cells.add((x: x, y: y, z: z));
            model.setBlock(x, y, z, 0xff000000 | (direct ? cells.length : 1));
          }
        }
      }
      expect(cells.length, greaterThan(256));
      model.compact();
      expect(model.storageStats['chunkModes'], containsPair(direct ? 'direct' : 'palette', 1));
      final index = VoxelRayIndex(model);
      final cursor = index.query();
      for (var y = 0; y < 16; y++) {
        for (var z = 0; z < 16; z++) {
          for (var x = 0; x < 16; x++) {
            var expected = 0;
            for (final size in [16, 8, 4, 2, 1]) {
              final lowX = x ~/ size * size;
              final lowY = y ~/ size * size;
              final lowZ = z ~/ size * size;
              if (!cells.any(
                (b) =>
                    b.x >= lowX &&
                    b.x < lowX + size &&
                    b.y >= lowY &&
                    b.y < lowY + size &&
                    b.z >= lowZ &&
                    b.z < lowZ + size,
              )) {
                expected = size;
                break;
              }
            }
            expect(cursor.emptySpan(x, y, z), expected, reason: '$x,$y,$z');
          }
        }
      }
    });
  }

  test('solid compact chunks expose new holes after removal', () {
    final model = VoxelModel(width: 16, height: 16, depth: 16);
    for (var x = 0; x < 16; x++) {
      for (var y = 0; y < 16; y++) {
        for (var z = 0; z < 16; z++) {
          model.setBlock(x, y, z, 0xffffffff);
        }
      }
    }
    model.compact();
    final index = VoxelRayIndex(model);
    expect(index.query().emptySpan(0, 0, 0), 0);
    expect(index.query().emptySpan(15, 15, 15), 0);
    model.setBlock(0, 0, 0, 0);
    expect(index.query().emptySpan(0, 0, 0), 1);
    for (var x = 0; x < 2; x++) {
      for (var y = 0; y < 2; y++) {
        for (var z = 0; z < 2; z++) {
          model.setBlock(x, y, z, 0);
        }
      }
    }
    expect(index.query().emptySpan(0, 0, 0), 2);
    expect(index.query().emptySpan(2, 0, 0), 0);
  });

  test('hierarchy returns the largest aligned empty region', () {
    final random = math.Random(98231);
    final model = VoxelModel(width: 35, height: 19, depth: 21);
    for (var i = 0; i < 130; i++) {
      model.setBlock(random.nextInt(35), random.nextInt(19), random.nextInt(21), 0xffffffff);
    }
    final index = VoxelRayIndex(model);
    final cursor = index.query();
    for (var x = 0; x < model.width; x++) {
      for (var y = 0; y < model.height; y++) {
        for (var z = 0; z < model.depth; z++) {
          var expected = 0;
          for (final size in [16, 8, 4, 2, 1]) {
            final lowX = x ~/ size * size;
            final lowY = y ~/ size * size;
            final lowZ = z ~/ size * size;
            final occupied = model.blocks.any(
              (b) =>
                  b.x >= lowX && b.x < lowX + size && b.y >= lowY && b.y < lowY + size && b.z >= lowZ && b.z < lowZ + size,
            );
            if (!occupied) {
              expected = size;
              break;
            }
          }
          expect(cursor.emptySpan(x, y, z), expected, reason: '$x,$y,$z');
        }
      }
    }
    final builds = index.buildCount;
    index.query().emptySpan(0, 0, 0);
    expect(index.buildCount, builds);
    expect(index.payloadBytes, index.cachedChunkCount * 588);
  });

  test('edits rebuild only changed chunks and cursors keep snapshots', () {
    final model = VoxelModel(width: 32, height: 16, depth: 16)
      ..setBlock(1, 1, 1, 0xffffffff)
      ..setBlock(17, 1, 1, 0xffffffff);
    final index = VoxelRayIndex(model);
    final old = index.query();
    expect(old.emptySpan(1, 1, 1), 0);
    expect(index.query().emptySpan(17, 1, 1), 0);
    expect(index.buildCount, 2);
    model.setBlock(1, 1, 1, 0);
    model.setBlock(2, 1, 1, 0xffffffff);
    final fresh = index.query();
    expect(fresh.emptySpan(1, 1, 1), greaterThan(0));
    expect(fresh.emptySpan(2, 1, 1), 0);
    expect(fresh.emptySpan(17, 1, 1), 0);
    expect(index.buildCount, 3);
    expect(old.emptySpan(1, 1, 1), 0);
    model.clear();
    expect(index.query().emptySpan(1, 1, 1), 16);
    expect(index.cachedChunkCount, 0);
    model.setBlock(1, 1, 1, 0xffffffff);
    expect(index.query().emptySpan(1, 1, 1), 0);
    expect(index.buildCount, 4);
  });

  test('compaction and equal-volume resize cannot retain stale masks', () {
    final model = VoxelModel(width: 32, height: 16, depth: 16)..setBlock(17, 1, 1, 0xffffffff);
    final index = VoxelRayIndex(model);
    expect(index.query().emptySpan(17, 1, 1), 0);
    model.compact();
    expect(index.query().emptySpan(17, 1, 1), 0);
    model.resize(width: 16, height: 32, depth: 16);
    expect(index.query().emptySpan(1, 17, 1), 16);
    expect(index.cachedChunkCount, 0);
    model.setBlock(1, 17, 1, 0xffffffff);
    expect(index.query().emptySpan(1, 17, 1), 0);
  });
}
