import 'package:voxel_engine/src/shape/voxel_block_shape.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/spatial/voxel_shape_raycast.dart';
import 'package:test/test.dart';

List<VoxelMeshPart> mesh(VoxelModel model, {bool backing = true}) => meshVoxelRegion(
  VoxelMeshJob(
    region: (x: 0, y: 0, z: 0),
    chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
    width: model.width,
    height: model.height,
    depth: model.depth,
    rounded: true,
    seamBackingEnabled: backing,
  ),
);

void main() {
  test('ordinary L cap GPU front meets bridge and CPU at the same boundary', () {
    final model = VoxelModel(width: 3, height: 3, depth: 2)
      ..paint([(x: 0, y: 0, z: 0), (x: 0, y: 1, z: 0), (x: 1, y: 0, z: 0)], 0xffff0000);
    final parts = mesh(model);
    final frontVertices = <int>[];
    for (final part in parts.where((p) => p.kind == VoxelMeshKind.backingCaps)) {
      for (var i = 0; i < part.records.length; i += 3) {
        final code = part.records[i].toInt(), ids = part.records[i + 1].toInt();
        if (code & 127 != 1 || (code >> 7) & 127 != 1 || (code >> 14) & 127 != 0) {
          continue;
        }
        final corners = [ids & 7, (ids >> 3) & 7, (ids >> 6) & 7];
        if (corners.every((id) => id & 4 == 0)) frontVertices.addAll(corners);
      }
    }
    expect(frontVertices.length, 3, reason: 'the emitted L closure is one front triangle');
    for (final radius in [.25, 2.5, 5.0]) {
      final shape = VoxelBlockShape(cubeCornerRadius: radius);
      final expected = shape.backingInset;
      for (final corner in frontVertices) {
        expect(shape.backingBoundary((corner >> 2) & 1), expected);
      }
      const capPoint = 1.0 - .001;
      for (final (x, y) in [(.5, 1.0), (capPoint, capPoint)]) {
        expect(
          raycastVoxelShape(model, shape, x, y, -1, 0, 0, 1, maxDistance: 1 + expected - 1e-6),
          isNull,
          reason: 'no surface before the shared plane',
        );
        expect(
          raycastVoxelShape(model, shape, x, y, -1, 0, 0, 1, maxDistance: 1 + expected + 1e-6),
          isNotNull,
          reason: 'both bridge and closure reach the shared plane',
        );
      }
    }
  });

  test('three-axis cap and full backing have no mixed-grid interval', () {
    final model = VoxelModel(width: 2, height: 2, depth: 2)
      ..paint([
        for (var x = 0; x < 2; x++)
          for (var y = 0; y < 2; y++)
            for (var z = 0; z < 2; z++)
              if (x != 0 || y != 0 || z != 0) (x: x, y: y, z: z),
      ], 0xffff0000);
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5);
    expect(shape.backingBoundary(2), closeTo(1.25, 1e-9));
    expect(raycastVoxelShape(model, shape, 1.255, 1.0, 1.0, 1, 0, 0, maxDistance: .001), isNotNull);
    var foundCut = false;
    for (final part in mesh(model).where((p) => p.kind == VoxelMeshKind.backingCaps)) {
      for (var i = 0; i < part.records.length; i += 3) {
        final code = part.records[i].toInt(), ids = part.records[i + 1].toInt();
        if (code & 127 != 1 || (code >> 7) & 127 != 1 || (code >> 14) & 127 != 1) {
          continue;
        }
        final corners = [ids & 7, (ids >> 3) & 7, (ids >> 6) & 7]..sort();
        if (corners.join(',') != '1,2,4') continue;
        foundCut = true;
        for (final corner in corners) {
          final sum = [for (var axis = 0; axis < 3; axis++) shape.backingBoundary(1 + ((corner >> axis) & 1))]
              .reduce((a, b) => a + b);
          expect(sum, closeTo(2.75, 1e-9));
        }
      }
    }
    expect(foundCut, isTrue, reason: 'actual GPU records close the missing corner');
    for (final (distance, expectedHit) in [(.216665, false), (.216668, true)]) {
      expect(raycastVoxelShape(model, shape, .7, .7, .7, 1, 1, 1, maxDistance: distance) != null, expectedHit);
    }
  });

  test('disabled backing leaves partial seams open', () {
    final model = VoxelModel(width: 2, height: 2, depth: 1)
      ..paint([(x: 0, y: 0, z: 0), (x: 0, y: 1, z: 0), (x: 1, y: 0, z: 0)], 0xffff0000);
    final parts = mesh(model, backing: false);
    expect(parts.where((p) => p.kind == VoxelMeshKind.backingCaps || p.kind == VoxelMeshKind.backingFaces), isEmpty);
    const shape = VoxelBlockShape(cubeCornerRadius: 2.5, seamBackingEnabled: false);
    expect(raycastVoxelShape(model, shape, .99, .99, -1, 0, 0, 1), isNull);
  });
}
