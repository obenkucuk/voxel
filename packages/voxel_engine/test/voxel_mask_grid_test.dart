import 'dart:math' as math;

import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/spatial.dart';

double? _bruteRaycast(
  VoxelMaskGrid grid,
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  double limit,
) {
  double? nearest;
  grid.forEachCell((x, y, z) {
    final cMin = [x.toDouble(), y.toDouble(), z.toDouble()];
    final cMax = [(x + 1).toDouble(), (y + 1).toDouble(), (z + 1).toDouble()];
    final o = [ox, oy, oz];
    final d = [dx, dy, dz];
    var near = 0.0, far = limit;
    var valid = true;
    for (var axis = 0; axis < 3; axis++) {
      if (d[axis].abs() < 1e-12) {
        if (o[axis] < cMin[axis] || o[axis] > cMax[axis]) {
          valid = false;
          break;
        }
      } else {
        final a = (cMin[axis] - o[axis]) / d[axis];
        final b = (cMax[axis] - o[axis]) / d[axis];
        near = math.max(near, math.min(a, b));
        far = math.min(far, math.max(a, b));
      }
    }
    final prev = nearest;
    if (valid && near <= far && (prev == null || near < prev)) {
      nearest = near;
    }
  });
  return nearest;
}

void main() {
  test('VoxelMaskGrid validates bounds and uniqueness cleanly', () {
    final input = <VoxelCell>[(x: 1, y: 0, z: 2)];
    final grid = VoxelMaskGrid(width: 4, height: 4, depth: 4, cells: input);
    input.clear();
    expect(grid.length, 1);
    expect(grid.contains((x: 1, y: 0, z: 2)), isTrue);
    expect(grid.containsXYZ(0, 0, 0), isFalse);
    expect(grid.cells, [(x: 1, y: 0, z: 2)]);
    expect(() => VoxelMaskGrid(width: 0, height: 1, depth: 1, cells: const []), throwsArgumentError);
    expect(() => VoxelMaskGrid(width: 1, height: 1, depth: 1, cells: [(x: 1, y: 0, z: 0)]), throwsArgumentError);
    expect(
      () => VoxelMaskGrid(width: 1, height: 1, depth: 1, cells: [(x: 0, y: 0, z: 0), (x: 0, y: 0, z: 0)]),
      throwsArgumentError,
    );
  });

  test('greedyMaskFaces merges across chunk boundaries cleanly and handles huge sparse grids', () {
    final plane = VoxelMaskGrid(
      width: 64,
      height: 64,
      depth: 64,
      cells: [
        for (var x = 0; x < 64; x++)
          for (var y = 0; y < 64; y++) (x: x, y: y, z: 32),
      ],
    );
    expect(greedyMaskFaces(plane), hasLength(6));

    final sparse = VoxelMaskGrid(
      width: 1000000,
      height: 1000000,
      depth: 1000000,
      cells: [(x: 0, y: 0, z: 0), (x: 999999, y: 999999, z: 999999)],
    );
    expect(greedyMaskFaces(sparse), hasLength(12));
  });

  test('meshMaskRegions emits valid 8-byte VoxelFaces covering exact exposed faces across region seams', () {
    final grid = VoxelMaskGrid(
      width: 40,
      height: 8,
      depth: 40,
      cells: [
        // Bridges region 0 (x=0..31) and region 1 (x=32..39), plus Z seam at z=31/32.
        for (var x = 28; x < 36; x++)
          for (var y = 0; y < 4; y++)
            for (var z = 28; z < 36; z++)
              if (!(x == 31 && y == 1 && z == 31)) (x: x, y: y, z: z),
      ],
    );
    final regionMeshes = meshMaskRegions(grid, rgb: 0x384048);
    expect(regionMeshes, isNotEmpty);

    final coveredFaces = <(int, int, int, int, int)>{};
    for (final entry in regionMeshes) {
      final ox = entry.region.x * voxelRegionSize;
      final oy = entry.region.y * voxelRegionSize;
      final oz = entry.region.z * voxelRegionSize;
      for (final part in entry.parts) {
        expect(part.kind, VoxelMeshKind.faces);
        for (var k = 0; k < part.records.length; k += VoxelMeshRecord.wordsPerRecord) {
          final w0 = part.records[k];
          final w1 = part.records[k + 1];
          final rgb = VoxelMeshRecord.rgb(w1);
          expect(rgb, 0x384048);
          final x = VoxelMeshRecord.faceSubX(w0) ~/ 2 + ox;
          final y = VoxelMeshRecord.faceSubY(w0) ~/ 2 + oy;
          final z = VoxelMeshRecord.faceSubZ(w0) ~/ 2 + oz;
          final face = VoxelMeshRecord.faceId(w0);
          final du = VoxelMeshRecord.faceSubDu(w0) ~/ 2;
          final dv = VoxelMeshRecord.faceSubDv(w1) ~/ 2;
          final axis = face ~/ 2;
          final sign = face.isEven ? 1 : -1;
          final coords = [x, y, z];
          final plane = coords[axis];
          final u0 = coords[(axis + 1) % 3];
          final v0 = coords[(axis + 2) % 3];
          for (var u = u0; u < u0 + du; u++) {
            for (var v = v0; v < v0 + dv; v++) {
              expect(
                coveredFaces.add((axis, sign, plane, u, v)),
                isTrue,
                reason: 'Overlapping quad at region ${entry.region}',
              );
            }
          }
        }
      }
    }

    final expectedFaces = <(int, int, int, int, int)>{};
    grid.forEachCell((x, y, z) {
      final xyz = [x, y, z];
      for (var axis = 0; axis < 3; axis++) {
        for (final sign in [-1, 1]) {
          final n = List<int>.of(xyz)..[axis] += sign;
          if (!grid.containsXYZ(n[0], n[1], n[2])) {
            expectedFaces.add((axis, sign, xyz[axis] + (sign > 0 ? 1 : 0), xyz[(axis + 1) % 3], xyz[(axis + 2) % 3]));
          }
        }
      }
    });
    expect(coveredFaces, expectedFaces);
  });

  test('hierarchical 16^3 / 4^3 raycast matches brute-force cell AABBs across 1920 random rays', () {
    final random = math.Random(7619);
    for (var fixture = 0; fixture < 12; fixture++) {
      final dims = fixture.isEven ? [5, 4, 3] : [35, 8, 33];
      final cells = <VoxelCell>{};
      for (var i = 0; i < 40; i++) {
        cells.add((x: random.nextInt(dims[0]), y: random.nextInt(dims[1]), z: random.nextInt(dims[2])));
      }
      final grid = VoxelMaskGrid(width: dims[0], height: dims[1], depth: dims[2], cells: cells);
      for (var ray = 0; ray < 160; ray++) {
        final o = [
          for (var axis = 0; axis < 3; axis++)
            ray % 4 == 0 ? random.nextInt(dims[axis] + 1).toDouble() : random.nextDouble() * (dims[axis] + 4) - 2,
        ];
        final d = [
          for (var axis = 0; axis < 3; axis++)
            ray % 5 == 0 ? (random.nextInt(3) - 1).toDouble() : random.nextDouble() * 2 - 1,
        ];
        final limit = ray % 7 == 0
            ? 0.0
            : ray % 3 == 0
            ? random.nextDouble() * 12
            : double.infinity;
        final expected = _bruteRaycast(grid, o[0], o[1], o[2], d[0], d[1], d[2], limit);
        final actual = grid.raycast(o[0], o[1], o[2], d[0], d[1], d[2], maxDistance: limit);
        expect(
          actual,
          expected == null ? isNull : closeTo(expected, 1e-7),
          reason: 'fixture=$fixture ray=$ray origin=$o dir=$d limit=$limit',
        );
      }
    }
  });

  test('raycast does not skip occupied neighbor chunk when grazing an empty 16^3 chunk boundary', () {
    final grid = VoxelMaskGrid(width: 32, height: 32, depth: 32, cells: const [(x: 16, y: 5, z: 2)]);
    final t = grid.raycast(16.0 - 5e-10, 0.5, 2.5, -1e-11, 1.0, 0.0);
    expect(t, closeTo(4.5, 1e-6));
  });

  test('large sparse grid (> 4096 chunks) exercises HashMap fallback for chunkAt, containsXYZ, and raycast', () {
    final random = math.Random(9137);
    final cells = <VoxelCell>{const (x: 16, y: 5, z: 2), const (x: 319, y: 319, z: 319)};
    for (var i = 0; i < 60; i++) {
      cells.add((x: random.nextInt(320), y: random.nextInt(320), z: random.nextInt(320)));
    }
    final grid = VoxelMaskGrid(width: 320, height: 320, depth: 320, cells: cells);

    expect(grid.chunkAt(1, 0, 0), isNotNull);
    expect(grid.chunkAt(19, 19, 19), isNotNull);
    expect(grid.chunkAt(0, 0, 0), isNull);
    expect(grid.chunkAt(-1, 0, 0), isNull);
    expect(grid.chunkAt(20, 0, 0), isNull);

    for (final c in cells) {
      expect(grid.containsXYZ(c.x, c.y, c.z), isTrue);
    }
    expect(grid.containsXYZ(0, 0, 0), isFalse);
    expect(grid.containsXYZ(320, 0, 0), isFalse);

    // Grazing boundary check on fallback path too.
    expect(grid.raycast(16.0 - 5e-10, 0.5, 2.5, -1e-11, 1.0, 0.0), closeTo(4.5, 1e-6));

    // Random rays + targeted hit rays against _bruteRaycast.
    final cellList = cells.toList();
    for (var ray = 0; ray < 200; ray++) {
      final List<double> o;
      final List<double> d;
      if (ray < 80) {
        final target = cellList[ray % cellList.length];
        o = [random.nextDouble() * 324 - 2, random.nextDouble() * 324 - 2, random.nextDouble() * 324 - 2];
        d = [target.x + 0.5 - o[0], target.y + 0.5 - o[1], target.z + 0.5 - o[2]];
      } else {
        o = [
          ray % 4 == 0 ? random.nextInt(321).toDouble() : random.nextDouble() * 328 - 4,
          ray % 4 == 0 ? random.nextInt(321).toDouble() : random.nextDouble() * 328 - 4,
          ray % 4 == 0 ? random.nextInt(321).toDouble() : random.nextDouble() * 328 - 4,
        ];
        d = [
          ray % 5 == 0 ? (random.nextInt(3) - 1).toDouble() : random.nextDouble() * 2 - 1,
          ray % 5 == 0 ? (random.nextInt(3) - 1).toDouble() : random.nextDouble() * 2 - 1,
          ray % 5 == 0 ? (random.nextInt(3) - 1).toDouble() : random.nextDouble() * 2 - 1,
        ];
      }
      final limit = ray % 7 == 0
          ? 0.0
          : ray % 3 == 0
          ? random.nextDouble() * 150
          : double.infinity;
      final expected = _bruteRaycast(grid, o[0], o[1], o[2], d[0], d[1], d[2], limit);
      final actual = grid.raycast(o[0], o[1], o[2], d[0], d[1], d[2], maxDistance: limit);
      expect(
        actual,
        expected == null ? isNull : closeTo(expected, 1e-6),
        reason: 'sparse ray=$ray origin=$o dir=$d limit=$limit',
      );
    }
  });

  test('VoxelMaskGrid plugs directly into raycastVoxels as a VoxelGridReader and overlay', () {
    final model = VoxelModel(width: 16, height: 16, depth: 16)..setBlock(10, 4, 4, 0xFFFF0000);
    final wall = VoxelMaskGrid(width: 16, height: 16, depth: 16, cells: const [(x: 5, y: 4, z: 4)]);

    // Direct raycast on VoxelMaskGrid as VoxelGridReader.
    final directHit = raycastVoxels(wall, 0.5, 4.5, 4.5, 1, 0, 0);
    expect(directHit, isNotNull);
    expect(directHit!.cell, (x: 5, y: 4, z: 4));

    // VoxelMaskGrid passed directly as overlay blocks rays before reaching the model block at x=10.
    final overlayHit = raycastVoxels(model, 0.5, 4.5, 4.5, 1, 0, 0, overlay: wall);
    expect(overlayHit, isNotNull);
    expect(overlayHit!.cell, (x: 5, y: 4, z: 4));

    // ParallelOrderedRaycaster also accepts VoxelMaskGrid directly as overlay
    // and hits the wall cell (5, 4, 4) -> index 1093 before the model cell (10, 4, 4) -> index 1098.
    final parallel = ParallelOrderedRaycaster(model: model, overlay: wall, dx: 1, dy: 0, dz: 0);
    expect(parallel.traceIndex(0.5, 4.5, 4.5), (4 * 16 + 4) * 16 + 5);
    final unoccluded = ParallelOrderedRaycaster(model: model, dx: 1, dy: 0, dz: 0);
    expect(unoccluded.traceIndex(0.5, 4.5, 4.5), (4 * 16 + 4) * 16 + 10);
  });
}
