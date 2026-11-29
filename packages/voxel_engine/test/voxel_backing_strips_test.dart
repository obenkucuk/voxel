import 'package:voxel_engine/src/shape/voxel_backing_junction.dart';
import 'package:voxel_engine/src/shape/voxel_backing_strips.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;

vm.Vector3 point(int id) => vm.Vector3((id & 1).toDouble(), ((id >> 1) & 1).toDouble(), ((id >> 2) & 1).toDouble());
vm.Vector3 normal(BackingJunctionTriangle t) => (point(t.b) - point(t.a)).cross(point(t.c) - point(t.a));

void main() {
  test('all strip pairs exactly preserve their source rectangle and winding', () {
    var count = 0;
    for (var mask = 0; mask < 256; mask++) {
      var used = 0;
      for (final strip in backingStrips(mask)) {
        count++;
        expect(used & strip.sourceMask, 0);
        used |= strip.sourceMask;
        final old = [strip.originalFirst, strip.originalSecond];
        final replacement = [strip.first, strip.second];
        Set<int> corners(List<BackingJunctionTriangle> ts) => {
          for (final t in ts) ...[t.a, t.b, t.c],
        };
        expect(corners(replacement), corners(old));
        final n = normal(old.first);
        for (final t in replacement) {
          expect(normal(t), n);
          expect(normal(t)[strip.axis], 0);
        }
        final area = old.fold<double>(0, (a, t) => a + normal(t).length);
        expect(replacement.fold<double>(0, (a, t) => a + normal(t).length), area);
      }
    }
    expect(count, greaterThan(0));
  });

  test('diagonal membranes merge all axes and split exactly at missing support', () {
    for (var axis = 0; axis < 3; axis++) {
      for (final hole in [false, true]) {
        final size = [2, 2, 2]..[axis] = 7;
        final model = VoxelModel(width: size[0], height: size[1], depth: size[2]);
        final u = (axis + 1) % 3, v = (axis + 2) % 3;
        for (var i = 0; i < 7; i++) {
          if (hole && i == 3) continue;
          for (var side = 0; side < 2; side++) {
            final c = [0, 0, 0]
              ..[axis] = i
              ..[u] = side
              ..[v] = 1 - side;
            model.setBlock(c[0], c[1], c[2], 0xFFFF0000);
          }
        }
        final parts = meshVoxelRegion(
          VoxelMeshJob(
            region: (x: 0, y: 0, z: 0),
            chunks: model.regionChunks((x: 0, y: 0, z: 0), 32),
            width: size[0],
            height: size[1],
            depth: size[2],
            rounded: true,
          ),
        );
        final intervals = <({int start, int end})>[];
        for (final p in parts.where((p) => p.kind == VoxelMeshKind.backingCaps)) {
          for (var i = 0; i < p.records.length; i += 3) {
            final pos = p.records[i].toInt(), ext = p.records[i + 1].toInt();
            final extra = ext >> 11;
            if (extra == 0) continue;
            expect((ext >> 9) & 3, axis);
            final start = (pos >> (axis * 7)) & 127;
            final end = start + extra + 1;
            intervals.add((start: start, end: end));
            expect(end, lessThanOrEqualTo(14));
            if (hole) expect(end <= 5 || start >= 8, isTrue);
          }
        }
        expect(intervals, isNotEmpty);
        // Two windings, two triangles each, one or two supported runs.
        expect(intervals.length, hole ? 8 : 4);
        expect(intervals.map((r) => (r.start, r.end)).toSet(), hole ? {(0, 5), (8, 13)} : {(0, 13)});
      }
    }
  });

  test('long strips stop at region bounds and retain the adjacent halo', () {
    for (var axis = 0; axis < 3; axis++) {
      final size = [2, 2, 2]..[axis] = 35;
      final model = VoxelModel(width: size[0], height: size[1], depth: size[2]);
      final u = (axis + 1) % 3, v = (axis + 2) % 3;
      for (var i = 0; i < 35; i++) {
        for (var side = 0; side < 2; side++) {
          final c = [0, 0, 0]
            ..[axis] = i
            ..[u] = side
            ..[v] = 1 - side;
          model.setBlock(c[0], c[1], c[2], 0xFFFF0000);
        }
      }
      for (var regionIndex = 0; regionIndex < 2; regionIndex++) {
        final r = [0, 0, 0]..[axis] = regionIndex;
        final region = (x: r[0], y: r[1], z: r[2]);
        final caps = meshVoxelRegion(
          VoxelMeshJob(
            region: region,
            chunks: model.regionChunks(region, 32),
            width: size[0],
            height: size[1],
            depth: size[2],
            rounded: true,
          ),
        ).where((p) => p.kind == VoxelMeshKind.backingCaps);
        var count = 0;
        for (final p in caps) {
          for (var i = 0; i < p.records.length; i += 3) {
            final code = p.records[i].toInt(), ext = p.records[i + 1].toInt();
            if (ext >> 11 == 0) continue;
            count++;
            expect((ext >> 9) & 3, axis);
            expect((code >> (axis * 7)) & 127, 0);
            expect((ext >> 11) + 1, regionIndex == 0 ? 64 : 5);
            expect(ext, lessThan(1 << 24));
          }
        }
        expect(count, 4);
      }
    }
  });
}
