import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/spatial.dart';

void main() {
  test('SignedPackedChunkKey round-trips negative and positive bounds', () {
    const samples = [
      (x: -65536, y: -65536, z: -65536),
      (x: -1, y: -1, z: -1),
      (x: 0, y: 0, z: 0),
      (x: 1, y: 7, z: -42),
      (x: 65535, y: 65535, z: 65535),
    ];
    for (final key in samples) {
      final packed = SignedPackedChunkKey.fromKey(key);
      expect(packed.raw, greaterThanOrEqualTo(0));
      expect(packed.raw, lessThan(1 << 51));
      expect(packed.toChunkKey, key);
    }
  });

  test('VoxelWorldGrid handles negative coordinates, ring overflow, and column updates', () {
    final grid = VoxelWorldGrid(ringSize: 4, sectionsY: 2, minChunkY: 0);
    expect(grid.loadedChunkCount, 0);
    expect((grid.width, grid.height, grid.depth), (0, 0, 0));

    // Cells straddling negative/positive boundaries: -1 is chunk -1 local 15.
    expect(grid.setCell(-1, 0, -1, 7), isTrue);
    expect(grid.setCell(-17, 16, -16, 9), isTrue);
    expect(grid.setCell(0, 0, 0, 3), isTrue);
    expect(grid.cellAt(-1, 0, -1), 7);
    expect(grid.cellAt(-17, 16, -16), 9);
    expect(grid.cellAt(0, 0, 0), 3);
    expect(grid.hasChunk(-1, 0, -1), isTrue);
    expect(grid.hasChunk(-2, 1, -1), isTrue);
    expect(grid.loadedChunkCount, 3);
    expect((grid.minX, grid.minY, grid.minZ), (-32, 0, -16));
    expect((grid.maxX, grid.maxY, grid.maxZ), (16, 32, 16));

    // Collide on ring slot (-1 & 3 == 3, 3 & 3 == 3): both must stay readable.
    expect(grid.setCell(3 * 16 + 2, 1, 3 * 16 + 4, 11), isTrue);
    expect(grid.cellAt(-1, 0, -1), 7);
    expect(grid.cellAt(3 * 16 + 2, 1, 3 * 16 + 4), 11);

    // Clearing the cell removes empty chunk and updates loaded bounds cleanly.
    expect(grid.setCell(3 * 16 + 2, 1, 3 * 16 + 4, 0), isTrue);
    expect(grid.hasChunk(3, 0, 3), isFalse);
    expect(grid.loadedChunkCount, 3);

    // putColumn writes 4096-byte sections in x + 16*(z + 16*yLocal) order.
    final column = Uint8List(2 * voxelChunkVolume);
    column[1 + 16 * (2 + 16 * 3)] = 5;
    column[voxelChunkVolume + 4 + 16 * (5 + 16 * 6)] = 8;
    grid.putColumn(-3, 2, column);
    expect(grid.cellAt(-3 * 16 + 1, 3, 2 * 16 + 2), 5);
    expect(grid.cellAt(-3 * 16 + 4, 16 + 6, 2 * 16 + 5), 8);

    grid.dropColumn(-3, 2);
    expect(grid.cellAt(-3 * 16 + 1, 3, 2 * 16 + 2), 0);
    expect(grid.hasChunk(-3, 0, 2), isFalse);
    expect(grid.hasChunk(-3, 1, 2), isFalse);
  });

  test('raycastVoxels traverses negative chunks on VoxelWorldGrid', () {
    final grid = VoxelWorldGrid(ringSize: 8, sectionsY: 2);
    grid.setCell(-20, 5, -3, 12);
    grid.setCell(10, 5, 0, 14);

    final negHit = raycastVoxels(grid, 5.5, 5.5, -2.5, -1, 0, 0);
    expect(negHit?.cell, (x: -20, y: 5, z: -3));
    expect(negHit?.normal, (x: 1, y: 0, z: 0));

    final orderedHit = raycastVoxels(
      grid,
      -25.5,
      5.5,
      -2.5,
      1,
      0,
      0,
      boundaryPolicy: VoxelRayBoundaryPolicy.orderedTouches,
    );
    expect(orderedHit?.cell, (x: -20, y: 5, z: -3));

    final parallel = ParallelOrderedRaycaster(model: grid, dx: 1, dy: 0, dz: 0);
    expect(parallel.traceIndex(-25.5, 5.5, -2.5), greaterThanOrEqualTo(0));
    expect(parallel.traceIndex(-25.5, 10.5, -2.5), -1);
  });
}
