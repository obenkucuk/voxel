import 'package:voxel_engine/src/shape/voxel_block_shape.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

VoxelMeshJob _job(VoxelModel model, {int step = 1, int regionX = 0, bool seamBackingEnabled = true, bool rounded = true}) =>
    VoxelMeshJob(
      region: (x: regionX, y: 0, z: 0),
      chunks: model.regionChunks((x: regionX, y: 0, z: 0), voxelRegionSize),
      width: model.width,
      height: model.height,
      depth: model.depth,
      step: step,
      rounded: rounded,
      seamBackingEnabled: seamBackingEnabled,
    );

List<({List<int> low, List<int> high, int face})> _faces(VoxelMeshJob job) => [
  for (final part in meshVoxelRegion(job))
    if (part.kind == VoxelMeshKind.backingFaces)
      for (var i = 0; i < part.records.length; i += 3) _decode(part.records[i].toInt(), part.records[i + 1].toInt()),
];

({List<int> low, List<int> high, int face}) _decode(int code, int extents) {
  final face = (code >> 21) & 7, axis = face ~/ 2;
  final low = [code & 127, (code >> 7) & 127, (code >> 14) & 127];
  final high = List<int>.of(low);
  high[(axis + 1) % 3] += extents & 127;
  high[(axis + 2) % 3] += (extents >> 7) & 127;
  return (low: low, high: high, face: face);
}

bool _frontCovers(VoxelMeshJob job, VoxelBlockShape shape, double x, double y) => _faces(job).any(
  (face) =>
      face.face == 5 &&
      face.low[2] == 0 &&
      x >= shape.backingBoundary(face.low[0]) &&
      x <= shape.backingBoundary(face.high[0]) &&
      y >= shape.backingBoundary(face.low[1]) &&
      y <= shape.backingBoundary(face.high[1]),
);

void main() {
  test('backing joins the flat core at every radius', () {
    expect(const VoxelBlockShape().hasBacking, isFalse);
    for (final radius in [.0001, .25, 2.5, 5.0]) {
      expect(VoxelBlockShape(cubeCornerRadius: radius).backingInset, (radius / 10).clamp(0, .49));
    }
  });

  test('disabled backing retains rounded cubes at coarse LOD', () {
    final model = VoxelModel(width: 2, height: 2, depth: 1)
      ..setBlock(0, 0, 0, 0xFFFFFFFF)
      ..setBlock(1, 0, 0, 0xFFFFFFFF)
      ..setBlock(0, 1, 0, 0xFFFFFFFF);
    for (final rounded in [false, true]) {
      for (final enabled in [false, true]) {
        for (final step in [1, 32]) {
          final parts = meshVoxelRegion(
            VoxelMeshJob(
              region: (x: 0, y: 0, z: 0),
              chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
              width: model.width,
              height: model.height,
              depth: model.depth,
              rounded: rounded,
              seamBackingEnabled: enabled,
              step: step,
            ),
          );
          final kinds = parts.map((part) => part.kind).toSet();
          expect(kinds.contains(VoxelMeshKind.roundedCubes), rounded);
          if (!enabled) {
            expect(kinds, isNot(contains(VoxelMeshKind.backingFaces)));
            expect(kinds, isNot(contains(VoxelMeshKind.backingCaps)));
          }
          if (!rounded) expect(kinds, contains(VoxelMeshKind.faces));
        }
      }
    }
    expect(const VoxelBlockShape(cubeCornerRadius: 1, seamBackingEnabled: false).hasBacking, isFalse);
  });

  test('backing boundaries are ordered and invert on both sides of zero', () {
    for (final radius in [.0001, .25, .5]) {
      final shape = VoxelBlockShape(cubeSize: 1, cubeCornerRadius: radius);
      for (var q = -5; q < 9; q++) {
        final lo = shape.backingBoundary(q);
        final hi = shape.backingBoundary(q + 1);
        expect(hi, greaterThan(lo));
        expect(shape.backingSubcellAt((lo + hi) / 2), q);
      }
    }
  });

  test('remaining wall has one continuous recessed skin across every seam', () {
    final model = VoxelModel(width: 2, height: 2, depth: 1);
    for (var y = 0; y < 2; y++) {
      for (var x = 0; x < 2; x++) {
        model.setBlock(x, y, 0, x == y ? 0xFFFF0000 : 0xFF00FF00);
      }
    }
    for (final radius in [.001, 2.5, 5.0]) {
      final shape = VoxelBlockShape(cubeCornerRadius: radius);
      final job = _job(model);
      const seam = 1.0;
      for (final point in [(.5, .5), (seam, .5), (.5, seam), (seam, seam)]) {
        expect(_frontCovers(job, shape, point.$1, point.$2), isTrue);
      }
      // Erosion of the whole rectangle is still a closed six-face box.
      expect(_faces(job).length, 6);
      expect(_frontCovers(job, shape, 0, .5), isFalse);
      expect(_frontCovers(job, shape, shape.extent(2), .5), isFalse);
    }
  });

  test('destroyed cube centers remain open beside bounded seam closures', () {
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    final model = VoxelModel(width: 2, height: 2, depth: 1)
      ..setBlock(0, 0, 0, 0xFFFF0000)
      ..setBlock(1, 0, 0, 0xFFFF0000)
      ..setBlock(0, 1, 0, 0xFFFF0000);
    expect(_frontCovers(_job(model), shape, 1.5, 1.5), isFalse);
    expect(_frontCovers(_job(model), shape, 1.0, 1.0), isFalse);
    expect(_frontCovers(_job(model), shape, 1.0, .5), isTrue);
    model.setBlock(0, 0, 0, 0);
    expect(_frontCovers(_job(model), shape, 1.0, .5), isFalse);
    expect(_frontCovers(_job(model), shape, 1.0, 1.0), isFalse);
  });

  test('coarse backing and facade use the same clipped halo sample', () {
    for (final step in [2, 16, 32]) {
      final effective = step.clamp(1, 16);
      final model = VoxelModel(width: 32 + effective, height: 1, depth: 1)
        ..setBlock(31, 0, 0, 0xFFFF0000)
        ..setBlock(32 + effective - 1, 0, 0, 0xFFFFFFFF);
      final left = _faces(_job(model, step: step));
      final right = _faces(_job(model, step: step, regionX: 1));
      // No artificial end face is emitted between the two coarse samples.
      expect(left.where((f) => f.face == 0), isEmpty);
      expect(right.where((f) => f.face == 1), isEmpty);
      expect(right.where((f) => f.face == 0).single.low[0], effective * 2 - 1);
    }
  });
}
