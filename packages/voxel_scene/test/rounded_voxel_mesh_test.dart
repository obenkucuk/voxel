import 'dart:typed_data';

import 'package:voxel_engine/meshing.dart';
import 'package:voxel_scene/board.dart';
import 'package:flutter_scene/gpu.dart' as gpu;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/worker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

VoxelMeshJob roundedJob(VoxelModel model, {int step = 1}) => VoxelMeshJob(
  region: (x: 0, y: 0, z: 0),
  chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
  width: model.width,
  height: model.height,
  depth: model.depth,
  rounded: true,
  step: step,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('GPU layout reads distinct rounded anchors and unit normals', () {
    final layout = VoxelGeometry.roundedVertexLayout.toGpuLayout();
    final vertexBuffer = layout.buffers[0];
    expect(vertexBuffer.stepMode, gpu.VertexStepMode.vertex);
    expect(layout.buffers[1].stepMode, gpu.VertexStepMode.instance);
    expect(layout.buffers[1].strideInBytes, VoxelMeshRecord.bytesPerRecord);
    expect(layout.buffers[1].attributes.single.format, gpu.VertexFormat.uint32x2);
    final anchorAttribute = vertexBuffer.attributes.singleWhere((a) => a.name == 'box_anchor');
    final normalAttribute = vertexBuffer.attributes.singleWhere((a) => a.name == 'box_normal');
    expect(anchorAttribute.format, gpu.VertexFormat.float32x3);
    expect(normalAttribute.format, gpu.VertexFormat.float32x3);
    final bytes = roundedBoxTemplate.vertices.buffer.asByteData();
    vm.Vector3 read(int index, int offset) {
      final start = index * vertexBuffer.strideInBytes + offset;
      return vm.Vector3(
        bytes.getFloat32(start, Endian.host),
        bytes.getFloat32(start + 4, Endian.host),
        bytes.getFloat32(start + 8, Endian.host),
      );
    }

    for (var i = 0; i < roundedBoxTemplate.vertices.length ~/ 6; i++) {
      final anchor = read(i, anchorAttribute.offsetInBytes);
      final normal = read(i, normalAttribute.offsetInBytes);
      expect(normal.length, closeTo(1, 1e-6), reason: 'GPU vertex $i normal');
      expect(anchor.x.abs(), 1);
      expect(anchor.y.abs(), 1);
      expect(anchor.z.abs(), 1);
    }
    final firstAnchor = read(0, anchorAttribute.offsetInBytes);
    final firstNormal = read(0, normalAttribute.offsetInBytes);
    expect((firstAnchor - firstNormal).length, greaterThan(1));
  });

  test('rounded template closes every patch with outward unit normals', () {
    final data = Float32List.fromList([
      for (final index in roundedBoxTemplate.indices) ...roundedBoxTemplate.vertices.getRange(index * 6, index * 6 + 6),
    ]);
    expect(roundedBoxTemplate.indices.length, 92 * 3);
    vm.Vector3 anchor(int i) => vm.Vector3(data[i * 6], data[i * 6 + 1], data[i * 6 + 2]);
    vm.Vector3 normal(int i) => vm.Vector3(data[i * 6 + 3], data[i * 6 + 4], data[i * 6 + 5]);
    final edges = <String, int>{};
    String key(vm.Vector3 p) =>
        [p.x, p.y, p.z].map((x) => x.toStringAsFixed(5)).join(',').replaceAll('-0.00000', '0.00000');
    for (final radius in [0.025, 0.25]) {
      edges.clear();
      vm.Vector3 position(int i) => anchor(i) * (0.5 - radius) + normal(i) * radius;
      for (var i = 0; i < data.length ~/ 6; i += 3) {
        final a = position(i), b = position(i + 1), c = position(i + 2);
        expect((b - a).cross(c - a).dot(normal(i) + normal(i + 1) + normal(i + 2)), greaterThan(0));
        for (var j = i; j < i + 3; j++) {
          expect(normal(j).length, closeTo(1, 1e-6));
          final p = position(j);
          expect(p.x.abs(), lessThanOrEqualTo(0.500001));
          expect(p.y.abs(), lessThanOrEqualTo(0.500001));
          expect(p.z.abs(), lessThanOrEqualTo(0.500001));
        }
        for (final (p, q) in [(a, b), (b, c), (c, a)]) {
          final ends = [key(p), key(q)]..sort();
          edges.update(ends.join('/'), (n) => n + 1, ifAbsent: () => 1);
        }
      }
      expect(edges.values.every((n) => n == 2), isTrue, reason: 'No open patch edges');
    }
    // Curved corners retract from the original cube silhouette.
    expect(data.length ~/ 6, 276);
  });

  test('rounded batches keep buried cubes', () {
    final model = VoxelModel(width: 2, height: 2, depth: 2);
    for (var y = 0; y < 2; y++) {
      for (var z = 0; z < 2; z++) {
        for (var x = 0; x < 2; x++) {
          model.setBlock(x, y, z, 0xFFFF0000);
        }
      }
    }
    final parts = meshVoxelRegion(roundedJob(model));
    expect(parts.map((p) => p.kind), [VoxelMeshKind.roundedCubes]);
    expect(parts[0].count, 8);
    expect(parts[0].gpuBytes, 8 * 8);
    expect(parts[0].faceCount, 8 * 62);
    expect(parts[0].triangleCount, 8 * 92);
  });

  test('rounded LOD clips edge cuboids and preserves first-solid color', () {
    final model = VoxelModel(width: 3, height: 2, depth: 1)
      ..setBlock(1, 0, 0, 0xFF0000FF)
      ..setBlock(0, 1, 0, 0xFFFF0000)
      ..setBlock(2, 0, 0, 0xFF00FF00);
    final cubes = meshVoxelRegion(roundedJob(model, step: 2)).first;
    expect(cubes.count, 2);
    expect(VoxelMeshRecord.rgb(cubes.records[1]), 0x0000FF);
    expect(VoxelMeshRecord.roundedSizeX(cubes.records[0]), 2);
    expect(VoxelMeshRecord.roundedSizeY(cubes.records[0]), 2);
    expect(VoxelMeshRecord.roundedSizeZ(cubes.records[1]), 1);
    expect(VoxelMeshRecord.roundedSizeX(cubes.records[2]), 1);
    expect(VoxelMeshRecord.roundedSizeY(cubes.records[2]), 2);
    expect(VoxelMeshRecord.roundedSizeZ(cubes.records[3]), 1);
  });

  test('rounded LOD caps step at sixteen', () {
    for (final (step, neighbor) in [(1, 32), (2, 33), (32, 47)]) {
      final model = VoxelModel(width: 64, height: 1, depth: 1)
        ..setBlock(31, 0, 0, 0xFFFF0000)
        ..setBlock(neighbor, 0, 0, 0xFF00FF00);
      final parts = meshVoxelRegion(roundedJob(model, step: step));
      expect(parts.map((p) => p.kind), [VoxelMeshKind.roundedCubes]);
      expect(parts.single.count, 1);
      expect(VoxelMeshRecord.roundedSizeX(parts.first.records[0]), step.clamp(1, 16));
    }
  });

  test('VoxelMeshRecord packs and unpacks max-range face and rounded records losslessly', () {
    const subPos21 = 127 | (127 << 7) | (127 << 14);
    final f0 = VoxelMeshRecord.packFaceWord0(subPos21, 5, 127);
    final f1 = VoxelMeshRecord.packFaceWord1(0xFFABCDEF, 127);
    expect(VoxelMeshRecord.faceSubX(f0), 127);
    expect(VoxelMeshRecord.faceSubY(f0), 127);
    expect(VoxelMeshRecord.faceSubZ(f0), 127);
    expect(VoxelMeshRecord.faceId(f0), 5);
    expect(VoxelMeshRecord.faceSubDu(f0), 127);
    expect(VoxelMeshRecord.faceSubDv(f1), 127);
    expect(VoxelMeshRecord.rgb(f1), 0xABCDEF);

    final r0 = VoxelMeshRecord.packRoundedWord0(31, 31, 31, 63, 63);
    final r1 = VoxelMeshRecord.packRoundedWord1(0x12ABCDEF, 63);
    expect(VoxelMeshRecord.roundedX(r0), 31);
    expect(VoxelMeshRecord.roundedY(r0), 31);
    expect(VoxelMeshRecord.roundedZ(r0), 31);
    expect(VoxelMeshRecord.roundedSizeX(r0), 63);
    expect(VoxelMeshRecord.roundedSizeY(r0), 63);
    expect(VoxelMeshRecord.roundedSizeZ(r1), 63);
    expect(VoxelMeshRecord.rgb(r1), 0xABCDEF);
  });

  test('native worker transfers rounded part metadata and frozen records', () async {
    final worker = await VoxelWorker.start();
    addTearDown(worker.dispose);
    final model = VoxelModel(width: 2, height: 1, depth: 1)
      ..setBlock(0, 0, 0, 0xFFFF0000)
      ..setBlock(1, 0, 0, 0xFF00FF00);
    final expected = meshVoxelRegion(roundedJob(model));
    final pending = worker.mesh(roundedJob(model));
    model.setBlock(1, 0, 0, 0);
    final actual = await pending;
    expect(actual.map((p) => p.kind), expected.map((p) => p.kind));
    expect(actual.map((p) => p.records.toList()), expected.map((p) => p.records.toList()));
    final next = await worker.mesh(roundedJob(model));
    expect(next.single.kind, VoxelMeshKind.roundedCubes);
    expect(next.single.count, 1);
  });
}
