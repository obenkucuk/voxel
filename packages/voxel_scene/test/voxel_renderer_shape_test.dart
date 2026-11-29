import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:voxel_scene/board.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/worker.dart';
import 'package:flutter_scene/scene.dart';
import 'package:flutter_scene/gpu.dart' as gpu;
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

class _Parameters extends Fake implements MaterialParameters {
  final floats = <String, double>{};
  @override
  void setFloat(String name, double value) {
    floats[name] = value;
  }

  @override
  double getFloat(String name) => floats[name] ?? 0;

  @override
  void setColor(String name, Color value) {}
}

class _Material extends Fake implements PreprocessedMaterial {
  @override
  final _Parameters parameters = _Parameters();
}

// Exercise custom projection wrappers without importing a scene UI type.
class _WrappedProjection extends CameraProjection {
  _WrappedProjection(this.lens);
  CameraProjection lens;

  @override
  vm.Matrix4 getProjectionMatrix(double aspectRatio, {vm.Vector2? jitter}) =>
      lens.getProjectionMatrix(aspectRatio, jitter: jitter);
}

class _Worker extends Fake implements VoxelWorker {
  final jobs = <VoxelMeshJob>[];
  final pending = <Completer<List<VoxelMeshPart>>>[];
  @override
  Map<String, Object> get measurementStats => const {};
  @override
  Future<List<VoxelMeshPart>> mesh(VoxelMeshJob job) {
    jobs.add(job);
    final completer = Completer<List<VoxelMeshPart>>();
    pending.add(completer);
    return completer.future;
  }

  int disposed = 0;
  @override
  void dispose() {
    disposed++;
  }
}

class _Geometry extends Geometry {
  _Geometry(this.radius, this.kind);
  double radius;
  bool inShadowPass = false;
  final VoxelMeshKind kind;
  MeshDrawSelection selector(MeshDrawContext context) => VoxelGeometry.selectRoundedDraw(
    context.pass,
    radius: radius,
    onShadowPass: (inShadow) => inShadowPass = inShadow,
  );
  @override
  void bind(
    dynamic pass,
    TransientWriter transientsBuffer,
    vm.Matrix4 modelTransform,
    vm.Matrix4 cameraTransform,
    vm.Vector3 cameraPosition, {
    gpu.Shader? shaderOverride,
    double depthBias = 0,
  }) {}
}

class _Factory extends Fake implements VoxelGeometry {
  final created = <_Geometry>[];
  final released = <_Geometry>[];
  int framesAdvanced = 0;
  int trimCalls = 0;
  int createMicros = 3000;
  @override
  Geometry create(VoxelMeshPart part, {bool optimized = false, double radius = 0}) {
    final result = _Geometry(radius, part.kind);
    created.add(result);
    // Force the upload budget to yield after one part, without GPU work.
    final watch = Stopwatch()..start();
    while (watch.elapsedMicroseconds < createMicros) {}
    return result;
  }

  @override
  void setCornerRadius(Geometry geometry, double radius) {
    (geometry as _Geometry).radius = radius;
  }

  @override
  MeshDrawSelector? drawSelectorFor(Geometry geometry) {
    final g = geometry as _Geometry;
    return g.kind == VoxelMeshKind.roundedCubes ? g.selector : null;
  }

  @override
  void advanceFrame() {
    framesAdvanced++;
  }

  @override
  void releaseGeometry(Geometry geometry) {
    released.add(geometry as _Geometry);
  }

  @override
  void releaseNode(Node node) {
    for (final child in node.children) {
      final mesh = child.mesh;
      if (mesh == null) continue;
      for (final p in mesh.primitives) {
        releaseGeometry(p.geometry);
      }
    }
  }

  @override
  void trimBufferPool({int maxBytes = 4 * 1024 * 1024}) {
    trimCalls++;
  }
}

VoxelMeshPart part(VoxelMeshKind kind) => VoxelMeshPart(Float32List.fromList([0, 4161, 0xFF0000.toDouble()]), kind: kind);

// Exercise memory policy without allocating large arrays or GPU buffers.
class _SizedPart extends VoxelMeshPart {
  _SizedPart(this.gpuBytes) : super(Float32List(3));
  @override
  final int gpuBytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Worker worker;
  late _Factory factory;
  late VoxelRenderer renderer;
  late void Function() tick;
  setUp(() {
    worker = _Worker();
    factory = _Factory();
    renderer = VoxelRenderer(
      model: VoxelModel(width: 1, height: 1, depth: 1)..setBlock(0, 0, 0, 0xFFFF0000),
      worker: worker,
      geometry: factory,
      material: _Material(),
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

  test('orthographic wrapper LOD follows pixels rather than eye distance', () async {
    renderer.setDetailStep(null);
    final lens = OrthographicProjection(size: const OrthographicSize.height(250), far: 4000);
    final projection = _WrappedProjection(lens);
    final center = vm.Vector3(0, .5, 0);
    final node = Node()..lookAtFrom(center - vm.Vector3(0, 0, 1000), center);
    final camera = NodeCamera(node, projection);
    var viewport = const Size(500, 500);
    void frame() => renderer.tick(camera, viewport, .01, vm.Vector3(0, -1, 0));
    Future<void> install() async {
      await finish([]);
      frame();
    }

    frame();
    expect(worker.jobs.single.step, 1); // Two pixels per world unit.
    await install();
    node.lookAtFrom(center - vm.Vector3(0, 0, 50), center);
    frame();
    expect(worker.jobs, hasLength(1));
    expect((renderer.measurementStats['lodSteps'] as Map)['1'], 1);

    // Each lens change must refresh before the existing 200 ms timeout.
    lens.size = const OrthographicSize.height(1000);
    frame();
    expect(worker.jobs.last.step, 4); // Half a pixel per world unit.
    expect(worker.jobs, hasLength(2));
    await install();
    lens.zoom = 2;
    frame();
    expect(worker.jobs.last.step, 2);
    expect(worker.jobs, hasLength(3));
    await install();
    viewport = const Size(1000, 1000);
    frame();
    expect(worker.jobs.last.step, 1);
    expect(worker.jobs, hasLength(4));
    await install();

    renderer.setVisibilityEnabled(true);
    frame();
    expect(renderer.measurementStats['visibleRegions'], 1);
    lens.offset = vm.Vector2(1000, 0);
    frame();
    expect(renderer.measurementStats['visibleRegions'], 0);
    lens.offset = vm.Vector2.zero();
    frame();
    expect(renderer.measurementStats['visibleRegions'], 1);
    lens.far = 1;
    frame();
    expect(renderer.measurementStats['visibleRegions'], 0);
    // A profile switch also invalidates culling immediately.
    projection.lens = PerspectiveProjection(far: 4000);
    frame();
    expect(renderer.measurementStats['visibleRegions'], 1);
  });

  void useRegionFixture(int step) {
    renderer.dispose();
    worker = _Worker();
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
      material: _Material(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: .25),
    );
    renderer.setDetailStep(step);
    renderer.setVisibilityEnabled(false);
    final camera = PerspectiveCamera(position: vm.Vector3(150, 150, 150), target: vm.Vector3.zero());
    tick = () => renderer.tick(camera, const Size(500, 500), .01, vm.Vector3(0, -1, 0));
  }

  Future<void> settleRegions() async {
    for (var i = 0; i < 200; i++) {
      tick();
      if (worker.pending.isNotEmpty && !worker.pending.last.isCompleted) {
        worker.pending.last.complete([]);
        await Future<void>.delayed(Duration.zero);
      }
      if (renderer.isIdle) return;
    }
    fail('Renderer did not settle');
  }

  void useParallelFixture({bool parallel = true}) {
    renderer.dispose();
    worker = _Worker();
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
      material: _Material(),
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
      await reply([part(VoxelMeshKind.faces)], newest: true);
    }
    expect(renderer.measurementStats['readyMeshResults'], 15);
    expect(renderer.measurementStats['meshJobsInFlight'], 1);
    await reply([part(VoxelMeshKind.faces)]);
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
      await reply([part(VoxelMeshKind.faces)]);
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
    await reply([part(VoxelMeshKind.faces)], newest: true);
    await reply([part(VoxelMeshKind.faces)]);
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
      await reply([part(VoxelMeshKind.faces)]);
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
    await reply([part(VoxelMeshKind.faces)]);
    await reply([part(VoxelMeshKind.faces)]);
    expect(renderer.root.children, isEmpty);
    expect(renderer.measurementStats['readyMeshResults'], 0);
  });

  test('parallel replies enforce the combined ready-byte budget', () async {
    useParallelFixture();
    tick();
    const mb = 1024 * 1024;
    await reply([_SizedPart(6 * mb)], newest: true);
    final rejectedKey = worker.jobs.first.region;
    await reply([_SizedPart(3 * mb)]);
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
    await finish([part(VoxelMeshKind.roundedCubes)]);
    expect(worker.jobs, hasLength(2));
    expect(factory.created, isEmpty);
    for (var i = 1; i < VoxelRenderer.maxReadyMeshes; i++) {
      await finish([part(VoxelMeshKind.roundedCubes)]);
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
    await finish([part(VoxelMeshKind.roundedCubes)]);
    await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.backingFaces)]);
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
    for (var i = 0; i < VoxelRenderer.maxReadyMeshes; i++) {
      await finish([part(VoxelMeshKind.roundedCubes)]);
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
    await finish([_SizedPart(VoxelRenderer.readyMeshBudgetBytes)]);
    expect(worker.jobs, hasLength(1));
    expect(renderer.measurementStats['readyMeshResults'], 1);
    tick();
    expect(worker.jobs, hasLength(2));
    expect(renderer.root.children, hasLength(1));
  });

  test('camera changes discard queued regions that are no longer needed', () async {
    useRegionFixture(1);
    tick();
    await finish([part(VoxelMeshKind.roundedCubes)]);
    await finish([part(VoxelMeshKind.roundedCubes)]);
    renderer.setVisibilityEnabled(true);
    final camera = PerspectiveCamera(position: vm.Vector3(10000, 10000, 10000), target: vm.Vector3(20000, 20000, 20000));
    renderer.tick(camera, const Size(500, 500), .01, vm.Vector3(0, -1, 0));
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(renderer.measurementStats['dirtyNeededRegions'], 0);
    expect(factory.created, isEmpty);
  });

  test('model reset discards queued results even when region keys are reused', () async {
    useRegionFixture(1);
    tick();
    await finish([part(VoxelMeshKind.roundedCubes)]);
    await finish([part(VoxelMeshKind.roundedCubes)]);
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
    await finish([_SizedPart(3 * megabyte), _SizedPart(3 * megabyte)]);
    await finish([_SizedPart(3 * megabyte)]);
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
    await finish([_SizedPart(6 * megabyte)]);
    final key = worker.jobs.first.region;
    final cell = (x: key.x * 32 + 16, y: key.y * 32 + 16, z: key.z * 32 + 16);
    renderer.model.setBlock(cell.x, cell.y, cell.z, 0xff00ff00);
    renderer.invalidate(VoxelChange(chunks: {(x: cell.x ~/ 16, y: cell.y ~/ 16, z: cell.z ~/ 16)}, cells: [cell]));
    final largeBytes = VoxelRenderer.meshBudgetBytes - 4 * megabyte;
    await finish([_SizedPart(largeBytes)]);
    expect(renderer.measurementStats['readyMeshResults'], 1);
    expect(renderer.measurementStats['pendingUploadBytesEstimate'], largeBytes);
    tick();
    expect(renderer.root.children, hasLength(1));
  });

  test('late worker result cannot refill a disposed renderer', () async {
    useRegionFixture(1);
    tick();
    await finish([part(VoxelMeshKind.roundedCubes)]);
    renderer.dispose();
    await finish([part(VoxelMeshKind.roundedCubes)]);
    expect(worker.jobs, hasLength(2));
    expect(renderer.measurementStats['readyMeshResults'], 0);
    expect(renderer.root.children, isEmpty);
  });

  test('precise interior edit enqueues one mesh while unknown edits keep eight', () async {
    useRegionFixture(1);
    await settleRegions();
    expect(worker.jobs, hasLength(8));
    renderer.model.setBlock(20, 20, 20, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 20, y: 20, z: 20)]));
    expect(renderer.measurementStats['dirtyRegions'], 1);
    expect(renderer.isSurfaceCurrent((x: 20, y: 20, z: 20)), isFalse);
    expect(renderer.isSurfaceCurrent((x: 48, y: 48, z: 48)), isTrue);
    await settleRegions();
    expect(worker.jobs.skip(8).map((j) => j.region), [(x: 0, y: 0, z: 0)]);
    renderer.model.setBlock(20, 20, 20, 0xffff0000);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}));
    expect(renderer.measurementStats['dirtyRegions'], 8);
    await settleRegions();
    expect(worker.jobs, hasLength(17));
  });

  test('coarse resident inputs and diagonal fine halos remain invalidated', () async {
    useRegionFixture(16);
    await settleRegions();
    renderer.model.setBlock(20, 20, 20, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 20, y: 20, z: 20)]));
    expect(renderer.measurementStats['dirtyRegions'], 8);
    await settleRegions();
    renderer.setDetailStep(1);
    await settleRegions();
    renderer.model.setBlock(31, 31, 31, 0xff00ff00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 31, y: 31, z: 31)]));
    expect(renderer.measurementStats['dirtyRegions'], 8);
    await settleRegions();
  });

  test('unrelated precise edits preserve a valid in-flight region job', () async {
    useRegionFixture(1);
    await settleRegions();
    final before = worker.jobs.length;
    renderer.model.setBlock(48, 48, 48, 0xff00ff00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 3, y: 3, z: 3)}, cells: [(x: 48, y: 48, z: 48)]));
    tick();
    expect(worker.jobs.last.region, (x: 1, y: 1, z: 1));
    renderer.model.setBlock(20, 20, 20, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 20, y: 20, z: 20)]));
    await settleRegions();
    expect(worker.jobs, hasLength(before + 2));
    expect(renderer.measurementStats['discardedMeshJobs'], 0);
  });

  test('edits inside an in-flight input halo still expire that result', () async {
    useRegionFixture(16);
    await settleRegions();
    renderer.model.setBlock(48, 48, 48, 0xff00ff00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 3, y: 3, z: 3)}, cells: [(x: 48, y: 48, z: 48)]));
    tick();
    expect(worker.jobs.last.region, (x: 1, y: 1, z: 1));
    renderer.model.setBlock(20, 20, 20, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 20, y: 20, z: 20)]));
    await settleRegions();
    expect(renderer.measurementStats['discardedMeshJobs'], 1);
  });

  for (final step in [1, 16]) {
    test('precise edits respect staged upload halo at step $step', () async {
      useRegionFixture(step);
      await settleRegions();
      renderer.model.setBlock(48, 48, 48, 0xff00ff00);
      renderer.invalidate(const VoxelChange(chunks: {(x: 3, y: 3, z: 3)}, cells: [(x: 48, y: 48, z: 48)]));
      tick();
      expect(worker.jobs.last.region, (x: 1, y: 1, z: 1));
      await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.backingFaces)]);
      tick();
      expect(factory.created, hasLength(1));
      renderer.model.setBlock(20, 20, 20, 0);
      renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}, cells: [(x: 20, y: 20, z: 20)]));
      await settleRegions();
      expect(factory.created, hasLength(step == 1 ? 2 : 1));
      expect(renderer.isSurfaceCurrent((x: 48, y: 48, z: 48)), isTrue);
    });
  }

  test('new positive donor chunks discover regions and last removal cleans them', () async {
    renderer.dispose();
    worker = _Worker();
    final model = VoxelModel(width: 64, height: 64, depth: 64)..setBlock(60, 60, 60, 0xffff0000);
    renderer = VoxelRenderer(
      model: model,
      worker: worker,
      geometry: factory,
      material: _Material(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: .25),
    );
    renderer.setVisibilityEnabled(false);
    renderer.setDetailStep(1);
    await settleRegions();
    expect(renderer.regionCount, 1);
    model.setBlock(36, 36, 36, 0xff00ff00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 2, y: 2, z: 2)}, cells: [(x: 36, y: 36, z: 36)]));
    expect(renderer.regionCount, 8);
    renderer.setDetailStep(16);
    await settleRegions();
    expect(worker.jobs.map((j) => j.region), contains((x: 0, y: 0, z: 0)));
    model.setBlock(36, 36, 36, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 2, y: 2, z: 2)}, cells: [(x: 36, y: 36, z: 36)]));
    expect(renderer.regionCount, 1);
    await settleRegions();
    model.setBlock(60, 60, 60, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 3, y: 3, z: 3)}, cells: [(x: 60, y: 60, z: 60)]));
    expect(renderer.regionCount, 0);
    expect(renderer.root.children, isEmpty);
  });

  void useRecoveryCamera() {
    renderer.setDetailStep(null);
    final projection = PerspectiveCamera().projection as PerspectiveProjection;
    final pixelScale = 500 / (2 * math.tan(projection.fovRadiansY / 2));
    // Exactly two pixels per unit at bias zero: bias one requests step two.
    final center = vm.Vector3(15.5, 16, 15.5);
    final camera = PerspectiveCamera(
      position: center - vm.Vector3(0, 0, 16 * math.sqrt(3) + pixelScale / 2),
      target: center,
    );
    tick = () => renderer.tick(camera, const Size(500, 500), .2, vm.Vector3(0, -1, 0));
  }

  testWidgets('LOD recovers after quiet headroom and latches failed probes', (tester) async {
    useRecoveryCamera();
    Future<void> respond(int bytes) async {
      worker.pending.last.complete([_SizedPart(bytes)]);
      await tester.pump();
      tick();
      tick();
    }

    tick();
    expect(worker.jobs.single.step, 1);
    await respond(VoxelRenderer.meshBudgetBytes + 1);
    expect(worker.jobs.last.step, 2);
    await respond(1024);
    final coarseNode = renderer.root.children.single;
    await tester.pump(const Duration(seconds: 4));
    tick();
    expect(worker.jobs, hasLength(2));
    await tester.pump(const Duration(seconds: 1));
    tick();
    expect(worker.jobs.last.step, 1);
    expect(renderer.root.children.single, same(coarseNode));
    // A rejected improvement keeps the required mesh and cannot oscillate.
    await respond(VoxelRenderer.meshBudgetBytes + 1);
    expect(renderer.root.children.single, same(coarseNode));
    expect(worker.jobs.last.step, 2);
    await respond(1024);
    await tester.pump(const Duration(minutes: 1));
    tick();
    expect(worker.jobs, hasLength(4));
    // A real model edit permits a new probe. Successful recovery reaches the
    // original detail, rather than leaving the pressure bias permanent.
    renderer.model.setBlock(0, 0, 0, 0xFF0000FF);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}));
    tick();
    await respond(1024);
    await tester.pump(const Duration(seconds: 5));
    tick();
    expect(worker.jobs.last.step, 1);
    await respond(2048);
    expect(worker.jobs, hasLength(6));
    await tester.pump(const Duration(minutes: 1));
    tick();
    expect(worker.jobs, hasLength(6));
  });

  testWidgets('LOD recovery requires substantial memory headroom', (tester) async {
    useRecoveryCamera();
    tick();
    worker.pending.last.complete([_SizedPart(VoxelRenderer.meshBudgetBytes + 1)]);
    await tester.pump();
    tick();
    expect(worker.jobs.last.step, 2);
    worker.pending.last.complete([_SizedPart(VoxelRenderer.meshBudgetBytes ~/ 4)]);
    await tester.pump();
    tick();
    tick();
    await tester.pump(const Duration(minutes: 1));
    tick();
    expect(worker.jobs, hasLength(2));
    expect(renderer.root.children, hasLength(1));
  });

  test('backing toggle expires pending and staged jobs in both directions', () async {
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    tick();
    expect(worker.jobs.single.seamBackingEnabled, isTrue);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1, seamBackingEnabled: false));
    await finish([part(VoxelMeshKind.backingFaces)]);
    tick();
    expect(worker.jobs.length, 2);
    expect(worker.jobs.last.seamBackingEnabled, isFalse);
    expect(renderer.root.children, isEmpty);
    await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created.length, 1);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    tick();
    expect(worker.jobs.length, 3);
    expect(worker.jobs.last.seamBackingEnabled, isTrue);
    expect(renderer.root.children, isEmpty);
    await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.backingFaces)]);
    tick();
    tick();
    tick();
    expect(
      renderer.root.children.single.children.map((node) => (node.mesh!.primitives.single.geometry as _Geometry).kind),
      [VoxelMeshKind.roundedCubes, VoxelMeshKind.backingFaces],
    );
  });

  test('rounded detail is capped at sixteen even with backing disabled', () async {
    renderer.setDetailStep(32);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1, seamBackingEnabled: false));
    tick();
    expect(worker.jobs.single.step, 16);
    expect(worker.jobs.single.seamBackingEnabled, isFalse);
    await finish([]);
    tick();
    renderer.setShape(const VoxelBlockShape(seamBackingEnabled: false));
    tick();
    expect(worker.jobs.last.step, 32);
  });

  test('surface shading is uniform-only while physical mode expires old jobs', () async {
    final material = _Material(), reference = _Material();
    renderer.dispose();
    renderer = VoxelRenderer(
      model: VoxelModel(width: 1, height: 1, depth: 1)..setBlock(0, 0, 0, 0xFFFF0000),
      worker: worker,
      geometry: factory,
      material: material,
      referenceMaterial: reference,
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: 2.5),
    );
    renderer.setVisibilityEnabled(false);
    tick();
    expect(worker.jobs.single.rounded, isTrue);
    renderer.setShape(const VoxelBlockShape());
    renderer.setRoundingShading(true);
    await finish([part(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(worker.jobs.last.rounded, isFalse);
    expect(renderer.root.children, isEmpty);
    for (final enabled in [false, true, false]) {
      renderer.setRoundingShading(enabled);
      expect(material.parameters.floats['rounded_surface'], enabled ? 1 : 0);
      expect(reference.parameters.floats['rounded_surface'], enabled ? 1 : 0);
    }
    await finish([part(VoxelMeshKind.faces)]);
    tick();
    tick();
    final installed = renderer.root.children.single;
    final count = worker.jobs.length;
    renderer.setRoundingShading(true);
    tick();
    expect(worker.jobs.length, count);
    expect(renderer.root.children.single, same(installed));
  });

  test('zero crossings expire pending and staged geometry formats', () async {
    tick();
    expect(worker.jobs.single.rounded, isFalse);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    await finish([part(VoxelMeshKind.faces)]);
    tick();
    expect(worker.jobs.length, 2);
    expect(worker.jobs.last.rounded, isTrue);
    await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created.length, 1);
    expect(renderer.root.children, isEmpty);
    renderer.setShape(const VoxelBlockShape());
    tick();
    expect(worker.jobs.length, 3);
    expect(worker.jobs.last.rounded, isFalse);
    expect(renderer.root.children, isEmpty);
    await finish([part(VoxelMeshKind.faces)]);
    tick();
    tick();
    expect(
      renderer.root.children.single.children.single.mesh!.primitives.single.geometry,
      isA<_Geometry>().having((g) => g.kind, 'kind', VoxelMeshKind.faces),
    );
  });
  test('positive radius updates pending staged and resident geometry without jobs', () async {
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    tick();
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 2));
    await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created.single.radius, .2);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1.5));
    expect(factory.created.single.radius, .15);
    tick();
    tick();
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 2.5));
    expect(factory.created.map((g) => g.radius), [.25, .25]);
    tick();
    expect(worker.jobs.length, 1);
  });
  test('empty lower region owns caps from positive diagonal donors', () async {
    renderer.dispose();
    final model = VoxelModel(width: 33, height: 33, depth: 33)
      ..setBlock(32, 31, 31, 0xFFFF0000)
      ..setBlock(31, 32, 31, 0xFF00FF00)
      ..setBlock(31, 31, 32, 0xFF0000FF);
    renderer = VoxelRenderer(
      model: model,
      worker: worker,
      geometry: factory,
      material: _Material(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: 1),
    );
    renderer.setDetailStep(1);
    renderer.setVisibilityEnabled(false);
    expect(renderer.regionCount, 4);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1, seamBackingEnabled: false));
    expect(renderer.regionCount, 3);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    expect(renderer.regionCount, 4);
    for (var i = 0; i < 4; i++) {
      tick();
      expect(worker.jobs.length, i + 1);
      await finish([part(VoxelMeshKind.backingCaps)]);
      tick();
      tick();
    }
    expect(worker.jobs.map((job) => job.region), contains((x: 0, y: 0, z: 0)));
    model
      ..setBlock(32, 31, 31, 0)
      ..setBlock(31, 32, 31, 0)
      ..setBlock(31, 31, 32, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 2, y: 1, z: 1), (x: 1, y: 2, z: 1), (x: 1, y: 1, z: 2)}));
    expect(renderer.regionCount, 0);
    expect(renderer.root.children, isEmpty);
  });
  test('empty backed region is dirtied by an edit in its supporting chunk', () async {
    renderer.dispose();
    final model = VoxelModel(width: 80, height: 80, depth: 80);
    for (var y = 0; y < 80; y++) {
      model.fillLayer(y, 0xFFFF0000);
    }
    renderer = VoxelRenderer(
      model: model,
      worker: worker,
      geometry: factory,
      material: _Material(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: 1),
    );
    renderer.setDetailStep(1);
    renderer.setVisibilityEnabled(false);
    final camera = PerspectiveCamera(position: vm.Vector3(8, 48, 7), target: vm.Vector3(8, 48, 8));
    tick = () => renderer.tick(camera, const Size(500, 500), .2, vm.Vector3(0, -1, 0));
    tick();
    const interior = (x: 1, y: 1, z: 1);
    expect(worker.jobs.single.region, interior);
    // The mesh worker can omit all geometry for the fully occluded interior.
    // Drain all other jobs so a subsequent request must come from this edit.
    for (var i = 0; i < renderer.regionCount; i++) {
      await finish([]);
      tick();
      tick();
    }
    final before = worker.jobs.length;
    expect(before, renderer.regionCount);
    expect(renderer.root.children, isEmpty);
    // This cell is outside the region's immediate one-cell halo. Its storage
    // chunk participates in the conservative supporting-neighborhood proof.
    model.setBlock(16, 16, 16, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 1, y: 1, z: 1)}));
    tick();
    expect(worker.jobs, hasLength(before + 1));
    expect(worker.jobs.last.region, interior);
    await finish([part(VoxelMeshKind.roundedCubes)]);
    tick();
    tick();
    expect(renderer.root.children, hasLength(1));
  });

  test('roundedCubes attaches 36-index shadow proxy selector while interior seams disable shadow casting', () async {
    factory.createMicros = 0;
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1.8));
    tick();
    await finish([
      part(VoxelMeshKind.roundedCubes),
      part(VoxelMeshKind.backingFaces),
      part(VoxelMeshKind.backingCaps),
    ]);
    tick();

    final regionNode = renderer.root.children.single;
    expect(regionNode.children, hasLength(3));
    expect(regionNode.children[0].shadowCastingMode, ShadowCastingMode.on);
    expect(regionNode.children[1].shadowCastingMode, ShadowCastingMode.off);
    expect(regionNode.children[2].shadowCastingMode, ShadowCastingMode.off);

    final roundedPrimitive = regionNode.children[0].mesh!.primitives.single;
    final roundedGeometry = roundedPrimitive.geometry as _Geometry;
    expect(roundedPrimitive.drawSelector, isNotNull);
    expect(regionNode.children[1].mesh!.primitives.single.drawSelector, isNull);

    final shadowCtx = MeshDrawContext(pass: MeshDrawPass.shadow, cameraPosition: vm.Vector3.zero(), primaryView: false);
    final colorCtx = MeshDrawContext(pass: MeshDrawPass.color, cameraPosition: vm.Vector3.zero(), primaryView: true);

    expect(roundedPrimitive.drawSelector!(shadowCtx).indexCount, VoxelGeometry.shadowProxyIndexCount);
    expect(roundedGeometry.inShadowPass, isTrue);
    expect(roundedPrimitive.drawSelector!(colorCtx).isAll, isTrue);
    expect(roundedGeometry.inShadowPass, isFalse);

    // Extreme corner radii (> 0.30) safely fall back to full rounded shadow mesh.
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 4.0));
    expect(roundedPrimitive.drawSelector!(shadowCtx).isAll, isTrue);
    expect(roundedGeometry.inShadowPass, isFalse);
  });

  test('renderer deterministically releases GPU buffers on remesh, cancelled sliced upload, and dispose', () async {
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1.8));
    factory.createMicros = 0;
    tick();
    await finish([part(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created, hasLength(1));
    expect(factory.released, isEmpty);
    final firstInstalled = factory.created.single;

    // Remeshing the same region releases the superseded resident geometry immediately,
    // without releasing the newly installed replacement!
    renderer.model.setBlock(0, 0, 0, 0xFF00FF00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    tick();
    await finish([part(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created, hasLength(2));
    expect(factory.released, [same(firstInstalled)]);
    final secondInstalled = factory.created.last;

    // A multi-part upload cancelled mid-slice releases its partially uploaded part.
    factory.createMicros = 3000;
    renderer.model.setBlock(0, 0, 0, 0xFF0000FF);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    tick();
    await finish([part(VoxelMeshKind.roundedCubes), part(VoxelMeshKind.backingFaces)]);
    tick(); // Uploads part 0 and yields before committing!
    expect(factory.created, hasLength(3));
    final partialStaged = factory.created.last;
    renderer.model.setBlock(0, 0, 0, 0xFFFFFF00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    tick(); // Invalidates staged upload -> must release partialStaged while keeping secondInstalled!
    expect(factory.released, [same(firstInstalled), same(partialStaged)]);

    // Disposing the renderer releases the remaining resident region and trims the pool.
    renderer.dispose();
    expect(factory.released, [same(firstInstalled), same(partialStaged), same(secondInstalled)]);
    expect(factory.trimCalls, 1);
    expect(factory.framesAdvanced, greaterThan(0));
  });
}
