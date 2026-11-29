import 'dart:math';
import 'dart:typed_data';

import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

const red = 0xffaa3322, blue = 0xff2233aa;

VoxelMeshJob job(
  VoxelModel model, {
  ChunkKey region = (x: 0, y: 0, z: 0),
  int step = 1,
  bool rounded = true,
  bool backing = true,
  Map<int, int> colors = const {},
}) => VoxelMeshJob(
  region: region,
  chunks: model.regionChunks(region, 32),
  width: model.width,
  height: model.height,
  depth: model.depth,
  step: step,
  rounded: rounded,
  seamBackingEnabled: backing,
  renderColors: colors,
);

void same(VoxelMesher mesher, VoxelMeshJob input) {
  final actual = mesher.mesh(input), expected = meshVoxelRegion(input);
  expect(actual.map((p) => p.kind), expected.map((p) => p.kind));
  expect(actual.length, expected.length);
  for (var i = 0; i < expected.length; i++) {
    Uint8List bytes(Float32List f) => Uint8List.view(f.buffer, f.offsetInBytes, f.lengthInBytes);
    expect(bytes(actual[i].records), bytes(expected[i].records), reason: 'part $i / ${input.region}');
  }
}

void main() {
  test('incremental faces/caps preserve byte order through random edits and all halos', () {
    final random = Random(819273);
    final model = VoxelModel(width: 67, height: 35, depth: 37);
    for (var i = 0; i < 10000; i++) {
      model.setBlock(random.nextInt(67), random.nextInt(35), random.nextInt(37), i.isEven ? red : blue);
    }
    final mesher = VoxelMesher();
    final regions = [(x: 0, y: 0, z: 0), (x: 1, y: 0, z: 0), (x: 2, y: 1, z: 1)];
    for (var turn = 0; turn < 35; turn++) {
      for (final region in regions) {
        same(mesher, job(model, region: region, rounded: true, step: 1));
      }
      for (var n = 0; n < (turn % 8 + 1); n++) {
        // Exercise bit 31/32 and both neighboring region/chunk boundaries.
        final x = [0, 15, 16, 30, 31, 32, 33, 63, 64, 66][random.nextInt(10)];
        final y = [0, 1, 15, 16, 30, 31, 32, 34][random.nextInt(8)];
        final z = [0, 1, 15, 16, 30, 31, 32, 36][random.nextInt(8)];
        model.setBlock(x, y, z, [0, red, blue][random.nextInt(3)]);
      }
    }
    expect(mesher.measurementStats['mesherIncrementalUpdates'], greaterThan(0));
    expect(mesher.measurementStats['mesherCacheBytesEstimate'], lessThanOrEqualTo(mesher.maxCachedBytes));
  });

  test('bulk changes, replacement, equal-volume resize, colors and topology fall back safely', () {
    final model = VoxelModel(width: 16, height: 16, depth: 16)..fillLayer(0, red);
    final mesher = VoxelMesher();
    same(mesher, job(model));
    same(mesher, job(model));
    model.fillLayer(1, blue);
    same(mesher, job(model));
    expect(mesher.measurementStats['mesherIncrementalUpdates'], 0);
    for (final step in [4, 16, 1, 1]) {
      same(mesher, job(model, step: step));
    }
    for (final enabled in [false, true, true]) {
      same(mesher, job(model, backing: enabled));
    }
    for (final rounded in [false, true, true]) {
      same(mesher, job(model, rounded: rounded));
    }
    for (final color in [blue, red]) {
      same(mesher, job(model, rounded: false, colors: {red: color}));
    }
    final replacement = VoxelModel(width: 8, height: 32, depth: 16)..fillLayer(0, blue);
    same(mesher, job(replacement));
    same(mesher, job(replacement));
    same(mesher, job(model));
    model.clear();
    same(mesher, job(model));
    mesher.clear();
    expect(mesher.measurementStats['mesherCachedRegions'], 0);
  });

  test('output owns buffers and LRU respects byte and region caps', () {
    final model = VoxelModel(width: 96, height: 4, depth: 4)..fillLayer(0, red);
    final mesher = VoxelMesher(maxCachedRegions: 1, maxCachedBytes: 1024 * 1024);
    for (var i = 0; i < 3; i++) {
      final region = (x: i, y: 0, z: 0);
      same(mesher, job(model, region: region));
      same(mesher, job(model, region: region));
      expect(mesher.measurementStats['mesherCachedRegions'], lessThanOrEqualTo(1));
    }
    final input = job(model, region: (x: 2, y: 0, z: 0));
    final output = mesher.mesh(input);
    if (output.isNotEmpty) {
      output.first.records.fillRange(0, output.first.records.length, 0);
    }
    same(mesher, input);
    final tiny = VoxelMesher(maxCachedBytes: 1);
    same(tiny, input);
    same(tiny, input);
    expect(tiny.measurementStats['mesherCachedRegions'], 0);
  });
}
