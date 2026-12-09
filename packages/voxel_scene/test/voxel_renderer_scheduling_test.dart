import 'dart:ui';

import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_scene/board.dart';

import 'fixtures/voxel_renderer_test_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late TestWorker worker;
  late TestGeometryFactory factory;
  late VoxelRenderer renderer;
  late void Function() tick;
  setUp(() {
    worker = TestWorker();
    factory = TestGeometryFactory();
    renderer = VoxelRenderer(
      model: VoxelModel(width: 1, height: 1, depth: 1)..setBlock(0, 0, 0, 0xFFFF0000),
      worker: worker,
      geometry: factory,
      material: TestMaterial(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
    );
    renderer.setDetailStep(1);
    renderer.setVisibilityEnabled(false);
    final camera = PerspectiveCamera(position: vm.Vector3(0, 5, -10), target: vm.Vector3.zero());
    tick = () => renderer.tick(camera, const Size(500, 500), .01, vm.Vector3(0, -1, 0));
  });
  tearDown(() => renderer.dispose());
  Future<void> finish(List<VoxelMeshPart> parts) async {
    worker.pending.last.complete(parts);
    await Future<void>.delayed(Duration.zero);
  }

  void useRegionFixture(int step) {
    renderer.dispose();
    worker = TestWorker();
    final model = VoxelModel(width: 64, height: 64, depth: 64);
    for (final y in [16, 48]) {
      for (final z in [16, 48]) {
        for (final x in [16, 48]) {
          model.setBlock(x, y, z, 0xffff0000);
        }
      }
    }
    model.setBlock(20, 20, 20, 0xffff0000);
    renderer = VoxelRenderer(
      model: model,
      worker: worker,
      geometry: factory,
      material: TestMaterial(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: .25),
    );
    renderer.setDetailStep(step);
    renderer.setVisibilityEnabled(false);
    final camera = PerspectiveCamera(position: vm.Vector3(150, 150, 150), target: vm.Vector3.zero());
    tick = () => renderer.tick(camera, const Size(500, 500), .01, vm.Vector3(0, -1, 0));
  }

  void useParallelFixture({bool parallel = true}) {
    renderer.dispose();
    worker = TestWorker();
    factory.createMicros = 0;
    final model = VoxelModel(width: 96, height: 96, depth: 96);
    for (final y in [16, 48, 80]) {
      for (final z in [16, 48, 80]) {
        for (final x in [16, 48, 80]) {
          model.setBlock(x, y, z, 0xffff0000);
        }
      }
    }
    renderer = VoxelRenderer(
      model: model,
      worker: worker,
      parallelPreparation: parallel,
      geometry: factory,
      material: TestMaterial(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: .25),
    );
    renderer.setDetailStep(1);
    renderer.setVisibilityEnabled(false);
  }

  Future<void> reply(List<VoxelMeshPart> parts, {bool newest = false}) async {
    final pending = worker.pending.where((p) => !p.isCompleted);
    (newest ? pending.last : pending.first).complete(parts);
    await Future<void>.delayed(Duration.zero);
  }

  test('large initial preparation has two jobs and sixteen ready slots', () async {
    useParallelFixture();
    tick();
    expect(worker.jobs, hasLength(2));
    expect(renderer.measurementStats['readyMeshLimit'], 16);
    for (var i = 0; i < 15; i++) {
      await reply([testMeshPart(VoxelMeshKind.faces)], newest: true);
    }
    expect(renderer.measurementStats['readyMeshResults'], 15);
    expect(renderer.measurementStats['meshJobsInFlight'], 1);
    await reply([testMeshPart(VoxelMeshKind.faces)]);
    expect(worker.jobs, hasLength(16));
    expect(renderer.measurementStats['readyMeshResults'], 16);
    expect(factory.created, isEmpty);
    while ((renderer.measurementStats['readyMeshResults'] as int) > 0) {
      tick();
    }
    expect(renderer.measurementStats['meshJobsInFlight'], 2);
  });

  test('web/serial preparation retains four slots and one in-flight job', () async {
    useParallelFixture(parallel: false);
    tick();
    expect(worker.jobs, hasLength(1));
    for (var i = 0; i < 4; i++) {
      await reply([testMeshPart(VoxelMeshKind.faces)]);
    }
    expect(renderer.measurementStats['readyMeshResults'], 4);
    expect(renderer.measurementStats['meshJobsInFlight'], 0);
    expect(renderer.measurementStats['readyMeshLimit'], 4);
  });

  test('both parallel stale replies are discarded after reset', () async {
    useParallelFixture();
    tick();
    renderer.invalidate(const VoxelChange(reset: true));
    tick();
    await reply([testMeshPart(VoxelMeshKind.faces)], newest: true);
    await reply([testMeshPart(VoxelMeshKind.faces)]);
    expect(factory.created, isEmpty);
    expect(renderer.measurementStats['discardedMeshJobs'], 2);
    expect(renderer.measurementStats['meshJobsInFlight'], 2);
  });

  test('readiness reduces concurrency; edits/reset never re-enable it', () async {
    useParallelFixture();
    for (var i = 0; i < 100; i++) {
      tick();
      while (worker.pending.any((p) => !p.isCompleted)) {
        await reply([]);
      }
      tick();
      if (renderer.isIdle) break;
    }
    expect(renderer.isIdle, isTrue);
    expect(worker.disposed, 0);
    expect(renderer.measurementStats['meshConcurrency'], 1);
    expect(renderer.measurementStats['peakMeshConcurrency'], 2);
    expect(renderer.measurementStats['readyMeshLimit'], 4);
    renderer.model.setBlock(16, 16, 16, 0xff00ff00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 16, y: 16, z: 16)]));
    tick();
    expect(renderer.measurementStats['meshJobsInFlight'], 1);
    renderer.invalidate(const VoxelChange(reset: true));
    tick();
    await reply([]);
    for (var i = 0; i < 4; i++) {
      await reply([testMeshPart(VoxelMeshKind.faces)]);
    }
    expect(renderer.measurementStats['readyMeshResults'], 4);
    expect(renderer.measurementStats['meshJobsInFlight'], 0);
    expect(renderer.measurementStats['meshConcurrency'], 1);
  });

  test('dispose releases one session and rejects both late results', () async {
    useParallelFixture();
    tick();
    renderer.dispose();
    expect(worker.disposed, 1);
    await reply([testMeshPart(VoxelMeshKind.faces)]);
    await reply([testMeshPart(VoxelMeshKind.faces)]);
    expect(renderer.root.children, isEmpty);
    expect(renderer.measurementStats['readyMeshResults'], 0);
  });

  test('parallel replies enforce the combined ready-byte budget', () async {
    useParallelFixture();
    tick();
    const mb = 1024 * 1024;
    await reply([SizedPart(6 * mb)], newest: true);
    final rejectedKey = worker.jobs.first.region;
    await reply([SizedPart(3 * mb)]);
    expect(renderer.measurementStats['readyMeshResults'], 1);
    expect(renderer.measurementStats['pendingUploadBytesEstimate'], 6 * mb);
    expect(renderer.measurementStats['meshBackpressureDrops'], 1);
    tick();
    expect(worker.jobs.last.region, rejectedKey);
    expect(renderer.measurementStats['peakPendingUploadBytesEstimate'], 6 * mb);
  });

  test('worker fills four ready results without waiting for another frame', () async {
    useRegionFixture(1);
    factory.createMicros = 0;
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    expect(worker.jobs, hasLength(2));
    expect(factory.created, isEmpty);
    for (var i = 1; i < VoxelRendererConfig.defaults.maxReadyMeshes; i++) {
      await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    }
    expect(worker.jobs, hasLength(4));
    expect(renderer.measurementStats['readyMeshResults'], 4);
    tick();
    expect(worker.jobs, hasLength(5));
    // A cold JIT/GC pause may exhaust this frame's real-time budget early.
    tick();
    expect(renderer.root.children, hasLength(4));
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(renderer.measurementStats['peakReadyMeshResults'], 4);
  });

  test('ready regions share one upload budget and commit their last part immediately', () async {
    useRegionFixture(1);
    factory.createMicros = 3000;
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    await finish([testMeshPart(VoxelMeshKind.roundedCubes), testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(factory.created, hasLength(1));
    expect(renderer.root.children, hasLength(1));
    expect(renderer.measurementStats['readyMeshResults'], 1);
    tick();
    expect(factory.created, hasLength(2));
    expect(renderer.root.children, hasLength(1));
    tick();
    expect(factory.created, hasLength(3));
    expect(renderer.root.children, hasLength(2));
  });

  test('topology changes expire all queued results before any upload', () async {
    useRegionFixture(1);
    tick();
    for (var i = 0; i < VoxelRendererConfig.defaults.maxReadyMeshes; i++) {
      await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    }
    renderer.setShape(const VoxelBlockShape());
    tick();
    expect(factory.created, isEmpty);
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(renderer.measurementStats['pendingUploadBytesEstimate'], 0);
    expect(worker.jobs.last.rounded, isFalse);
  });

  test('large ready results backpressure the worker until consumed', () async {
    useRegionFixture(1);
    factory.createMicros = 0;
    tick();
    await finish([SizedPart(VoxelRendererConfig.defaults.readyMeshBudgetBytes)]);
    expect(worker.jobs, hasLength(1));
    expect(renderer.measurementStats['readyMeshResults'], 1);
    tick();
    expect(worker.jobs, hasLength(2));
    expect(renderer.root.children, hasLength(1));
  });

  test('camera changes discard queued regions that are no longer needed', () async {
    useRegionFixture(1);
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    renderer.setVisibilityEnabled(true);
    final camera = PerspectiveCamera(
      position: vm.Vector3(10000, 10000, 10000),
      target: vm.Vector3(20000, 20000, 20000),
    );
    renderer.tick(camera, const Size(500, 500), .01, vm.Vector3(0, -1, 0));
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(renderer.measurementStats['dirtyNeededRegions'], 0);
    expect(factory.created, isEmpty);
  });

  test('model reset discards queued results even when region keys are reused', () async {
    useRegionFixture(1);
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    renderer.invalidate(const VoxelChange(reset: true));
    tick();
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(factory.created, isEmpty);
    expect(worker.jobs, hasLength(3));
  });

  test('combined byte pressure waits for a queued region to finish before retry', () async {
    useRegionFixture(1);
    const megabyte = 1024 * 1024;
    tick();
    await finish([SizedPart(3 * megabyte), SizedPart(3 * megabyte)]);
    await finish([SizedPart(3 * megabyte)]);
    expect(worker.jobs, hasLength(2));
    expect(renderer.measurementStats['meshBackpressureDrops'], 1);
    tick();
    expect(worker.jobs, hasLength(2));
    tick();
    expect(worker.jobs, hasLength(3));
    expect(worker.jobs[2].region, worker.jobs[1].region);
    expect(renderer.measurementStats['peakPendingUploadBytesEstimate'], 6 * megabyte);
  });

  test('expired ready records do not consume another result memory allowance', () async {
    useRegionFixture(1);
    factory.createMicros = 0;
    const megabyte = 1024 * 1024;
    tick();
    await finish([SizedPart(6 * megabyte)]);
    final key = worker.jobs.first.region;
    final cell = (x: key.x * 32 + 16, y: key.y * 32 + 16, z: key.z * 32 + 16);
    renderer.model.setBlock(cell.x, cell.y, cell.z, 0xff00ff00);
    renderer.invalidate(VoxelChange(chunks: {(x: cell.x ~/ 16, y: cell.y ~/ 16, z: cell.z ~/ 16)}, cells: [cell]));
    final largeBytes = VoxelRendererConfig.defaults.meshBudgetBytes - 4 * megabyte;
    await finish([SizedPart(largeBytes)]);
    expect(renderer.measurementStats['readyMeshResults'], 1);
    expect(renderer.measurementStats['pendingUploadBytesEstimate'], largeBytes);
    tick();
    expect(renderer.root.children, hasLength(1));
  });

  test('late worker result cannot refill a disposed renderer', () async {
    useRegionFixture(1);
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    renderer.dispose();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    expect(worker.jobs, hasLength(2));
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(renderer.root.children, isEmpty);
  });

  test('sustained rapid edits commit intermediate meshes instead of starving', () async {
    factory.createMicros = 0;
    tick();
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.isIdle, isTrue);
    final initialNode = renderer.root.children.single;

    void editCell(int color) {
      renderer.model.setBlock(0, 0, 0, color);
      renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    }

    // First edit during an in-flight job still discards once to coalesce.
    editCell(0xFF00FF00);
    tick();
    editCell(0xFF0000FF);
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.measurementStats['discardedMeshJobs'], 1);
    expect(renderer.root.children.single, same(initialNode));

    // Once a region has already discarded, subsequent rapid edits must commit
    // forward progress and immediately keep remeshing for the newest edit.
    editCell(0xFFFFFF00);
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.measurementStats['discardedMeshJobs'], 1);
    final intermediateNode = renderer.root.children.single;
    expect(intermediateNode, isNot(same(initialNode)));
    expect(renderer.isSurfaceCurrent((x: 0, y: 0, z: 0)), isFalse);
    expect(renderer.isIdle, isFalse);

    // Continued edits while the next job is in flight keep committing without
    // discarding, then settle cleanly once edits stop.
    editCell(0xFFFF00FF);
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.measurementStats['discardedMeshJobs'], 1);
    final secondIntermediate = renderer.root.children.single;
    expect(secondIntermediate, isNot(same(intermediateNode)));
    expect(renderer.isSurfaceCurrent((x: 0, y: 0, z: 0)), isFalse);

    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.isSurfaceCurrent((x: 0, y: 0, z: 0)), isTrue);
    expect(renderer.isIdle, isTrue);
  });

  test('topology and LOD changes still discard in-flight jobs after prior edit discards', () async {
    factory.createMicros = 0;
    tick();
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();

    // Trigger one edit discard so anti-starvation is armed on the region.
    renderer.model.setBlock(0, 0, 0, 0xFF00FF00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    tick();
    renderer.model.setBlock(0, 0, 0, 0xFF0000FF);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.measurementStats['discardedMeshJobs'], 1);
    final beforeTopology = renderer.root.children.single;

    // A topology change (sharp -> rounded) must never commit the stale sharp job.
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(renderer.measurementStats['discardedMeshJobs'], 2);
    expect(renderer.root.children.single, same(beforeTopology));
    expect(worker.jobs.last.rounded, isTrue);

    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(renderer.root.children.single, isNot(same(beforeTopology)));
    expect(renderer.isIdle, isTrue);
  });
}
