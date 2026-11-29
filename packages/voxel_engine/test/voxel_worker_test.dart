import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/worker/voxel_worker.dart';
import 'package:test/test.dart';

VoxelMeshJob job(VoxelModel model, {bool rounded = false, bool seamBackingEnabled = true}) => VoxelMeshJob(
  region: (x: 0, y: 0, z: 0),
  chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
  width: model.width,
  height: model.height,
  depth: model.depth,
  rounded: rounded,
  seamBackingEnabled: seamBackingEnabled,
);

List<List<double>> records(List<VoxelMeshPart> parts) => [for (final part in parts) part.records.toList()];

void main() {
  test('worker keeps incremental region state across immutable arrivals', () async {
    final worker = await VoxelWorker.start();
    addTearDown(worker.dispose);
    final model = VoxelModel(width: 8, height: 4, depth: 8)..fillLayer(0, 0xffffffff);
    for (var i = 0; i < 8; i++) {
      final input = job(model, rounded: true);
      final expected = meshVoxelRegion(input);
      final result = await worker.mesh(input);
      expect(result.map((p) => p.kind), expected.map((p) => p.kind));
      expect(records(result), records(expected));
      model.setBlock(i, 1, 0, 0xffcc2233);
    }
    expect(worker.measurementStats['mesherIncrementalUpdates'], greaterThan(0));
    expect(worker.measurementStats['mesherCacheBytesEstimate'], inInclusiveRange(1, 8 * 1024 * 1024));
  });

  test('worker freezes input, reuses snapshots and observes edits/replacements', () async {
    final worker = await VoxelWorker.start();
    addTearDown(worker.dispose);
    final model = VoxelModel(width: 4, height: 4, depth: 4)..setBlock(1, 1, 1, 0xFFFF0000);
    final expected = records(meshVoxelRegion(job(model)));
    expect(expected, isNotEmpty);
    final pending = worker.mesh(job(model));
    model.setBlock(2, 1, 1, 0xFF00FF00);
    expect(records(await pending), expected);
    expect(records(await worker.mesh(job(model))), records(meshVoxelRegion(job(model))));
    final copied = worker.measurementStats['workerChunksCopied'];
    await worker.mesh(job(model));
    expect(worker.measurementStats['workerChunksCopied'], copied);
    expect(worker.measurementStats['workerInputCacheHits'], greaterThan(0));
    final replacement = VoxelModel(width: 4, height: 4, depth: 4)..setBlock(0, 0, 0, 0xFF0000FF);
    expect(records(await worker.mesh(job(replacement))), records(meshVoxelRegion(job(replacement))));
    replacement.setBlock(0, 0, 0, 0);
    expect(await worker.mesh(job(replacement)), isEmpty);
  });

  test('worker snapshots the backing flag independently of reused chunk data', () async {
    final worker = await VoxelWorker.start();
    addTearDown(worker.dispose);
    final model = VoxelModel(width: 2, height: 1, depth: 1)
      ..setBlock(0, 0, 0, 0xFFFFFFFF)
      ..setBlock(1, 0, 0, 0xFFFFFFFF);
    for (final enabled in [true, false, true]) {
      final input = job(model, rounded: true, seamBackingEnabled: enabled);
      final expected = meshVoxelRegion(input);
      final result = await worker.mesh(input);
      expect(result.map((part) => part.kind), expected.map((part) => part.kind));
      expect(records(result), records(expected));
      expect(result.any((part) => part.kind == VoxelMeshKind.backingFaces), enabled);
    }
    expect(worker.measurementStats['workerInputCacheHits'], greaterThan(0));
  });

  test('busy and disposed workers reject work and finish pending futures', () async {
    final worker = await VoxelWorker.start();
    final model = VoxelModel(width: 2, height: 2, depth: 2)..setBlock(0, 0, 0, 0xFFFFFFFF);
    final pending = worker.mesh(job(model));
    final rejected = expectLater(worker.mesh(job(model)), throwsStateError);
    final canceled = expectLater(pending, throwsStateError);
    worker.dispose();
    await rejected;
    await canceled;
    await expectLater(worker.mesh(job(model)), throwsStateError);
    worker.dispose();
  });
}
