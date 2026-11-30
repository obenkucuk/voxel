import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

const red = 0xffaa3322, blue = 0xff2233aa;

VoxelMeshJob job(
  VoxelModel model, {
  ChunkKey region = (x: 0, y: 0, z: 0),
  int step = 1,
  bool rounded = true,
  Map<int, int> colors = const {},
}) => VoxelMeshJob(
  region: region,
  chunks: model.regionChunks(region, 32),
  width: model.width,
  height: model.height,
  depth: model.depth,
  step: step,
  rounded: rounded,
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

  test('incremental rounded mesher skips unchanged VoxelChunkReader snapshots in O(1)', () {
    final chunk0 = VoxelChunk()..set(VoxelLocalIndex.fromCoords(2, 3, 4).raw, red);
    final chunk1 = VoxelChunk()
      ..set(VoxelLocalIndex.fromCoords(1, 2, 3).raw, blue)
      ..set(VoxelLocalIndex.fromCoords(5, 6, 7).raw, red);

    final snap0 = _CountingChunkReader(VoxelChunkSnapshot.decode(chunk0.snapshotBytes()));
    final snap1 = _CountingChunkReader(VoxelChunkSnapshot.decode(chunk1.snapshotBytes()));

    VoxelMeshJob snapshotJob(VoxelChunkReader c0, VoxelChunkReader c1) => VoxelMeshJob(
      region: (x: 0, y: 0, z: 0),
      chunks: {(x: 0, y: 0, z: 0): c0, (x: 1, y: 0, z: 0): c1},
      width: 32,
      height: 16,
      depth: 16,
      step: 1,
      rounded: true,
    );

    final mesher = VoxelMesher();
    // Warm up recent tracking and populate the region cache.
    same(mesher, snapshotJob(snap0, snap1));
    same(mesher, snapshotJob(snap0, snap1));
    expect(mesher.measurementStats['mesherCachedRegions'], 1);

    // Mutate only chunk 0 via a newly decoded snapshot; neighbor chunk 1 stays identical.
    final updatedChunk0 = VoxelChunk()
      ..set(VoxelLocalIndex.fromCoords(2, 3, 4).raw, red)
      ..set(VoxelLocalIndex.fromCoords(8, 3, 4).raw, blue);
    final updatedSnap0 = _CountingChunkReader(VoxelChunkSnapshot.decode(updatedChunk0.snapshotBytes()));

    snap0.gets = 0;
    snap1.gets = 0;
    final job1 = snapshotJob(updatedSnap0, snap1);
    final actual1 = mesher.mesh(job1);
    expect(mesher.measurementStats['mesherIncrementalUpdates'], 1);
    expect(snap1.gets, 0);
    expect(updatedSnap0.gets, greaterThan(0));
    final expected1 = meshVoxelRegion(job1);
    expect(actual1.length, expected1.length);
    for (var i = 0; i < expected1.length; i++) {
      expect(actual1[i].records, expected1[i].records);
    }

    // Re-meshing with the exact same snapshots touches neither chunk.
    updatedSnap0.gets = 0;
    snap1.gets = 0;
    final actual2 = mesher.mesh(job1);
    expect(mesher.measurementStats['mesherIncrementalUpdates'], 2);
    expect(updatedSnap0.gets, 0);
    expect(snap1.gets, 0);
    expect(actual2.length, expected1.length);
    for (var i = 0; i < expected1.length; i++) {
      expect(actual2[i].records, expected1[i].records);
    }
  });

  test('colorWriteRevision drives removal-only fast path including uniform-to-palette transitions', () {
    final model = VoxelModel(width: 32, height: 16, depth: 16);
    for (var y = 0; y < 16; y++) {
      for (var z = 0; z < 16; z++) {
        for (var x = 0; x < 16; x++) {
          model.setBlock(x, y, z, red);
        }
      }
    }
    model.compact();
    final chunk0 = model.chunkReader((x: 0, y: 0, z: 0))! as VoxelChunk;
    expect(chunk0.storageMode, VoxelStorageMode.uniform);
    final revAfterCompact = chunk0.colorWriteRevision;

    final mesher = VoxelMesher();
    // Warm up recent tracking and populate cache while chunk 0 is uniform.
    same(mesher, job(model));
    same(mesher, job(model));

    // 1. Single-cell removal from a uniform chunk transitions it to palette without incrementing colorWriteRevision.
    model.setBlock(5, 6, 7, 0);
    expect(chunk0.storageMode, VoxelStorageMode.palette);
    expect(chunk0.colorWriteRevision, revAfterCompact);
    same(mesher, job(model));

    // 2. Subsequent single-cell removal uses removalsOnly fast path cleanly.
    model.setBlock(8, 9, 10, 0);
    expect(chunk0.colorWriteRevision, revAfterCompact);
    same(mesher, job(model));

    // 3. Single-cell repaint increments colorWriteRevision and preserves byte-exact output.
    model.setBlock(4, 6, 7, blue);
    expect(chunk0.colorWriteRevision, revAfterCompact + 1);
    same(mesher, job(model));

    // 4. Single-cell placement increments colorWriteRevision and preserves byte-exact output.
    model.setBlock(5, 6, 7, red);
    expect(chunk0.colorWriteRevision, revAfterCompact + 2);
    same(mesher, job(model));

    // compact() must not alter colorWriteRevision.
    model.compact();
    expect(chunk0.colorWriteRevision, revAfterCompact + 2);
    expect(mesher.measurementStats['mesherIncrementalUpdates'], greaterThanOrEqualTo(4));
  });
}

final class _CountingChunkReader implements VoxelChunkReader {
  _CountingChunkReader(this._inner);
  final VoxelChunkSnapshot _inner;
  int gets = 0;

  @override
  int get(int index) {
    gets++;
    return _inner.get(index);
  }

  @override
  bool get isFullySolid => _inner.isFullySolid;

  @override
  VoxelChunkOccupancy? get occupancy => _inner.occupancy;

  @override
  void forEachOccupied(void Function(int index, int color) visit) => _inner.forEachOccupied(visit);
}
