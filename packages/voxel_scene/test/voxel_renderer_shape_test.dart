import 'dart:math' as math;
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

  test('orthographic wrapper LOD follows pixels rather than eye distance', () async {
    renderer.setDetailStep(null);
    final lens = OrthographicProjection(size: const OrthographicSize.height(250), far: 4000);
    final projection = WrappedProjection(lens);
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
      await finish([testMeshPart(VoxelMeshKind.roundedCubes), testMeshPart(VoxelMeshKind.faces)]);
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
    worker = TestWorker();
    final model = VoxelModel(width: 64, height: 64, depth: 64)..setBlock(60, 60, 60, 0xffff0000);
    renderer = VoxelRenderer(
      model: model,
      worker: worker,
      geometry: factory,
      material: TestMaterial(),
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: .25),
    );
    renderer.setVisibilityEnabled(false);
    renderer.setDetailStep(1);
    await settleRegions();
    expect(renderer.regionCount, 1);
    model.setBlock(4, 4, 4, 0xff00ff00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 4, y: 4, z: 4)]));
    expect(renderer.regionCount, 2);
    renderer.setDetailStep(16);
    await settleRegions();
    expect(worker.jobs.map((j) => j.region), contains((x: 0, y: 0, z: 0)));
    model.setBlock(4, 4, 4, 0);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 4, y: 4, z: 4)]));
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
      worker.pending.last.complete([SizedPart(bytes)]);
      await tester.pump();
      tick();
      tick();
    }

    tick();
    expect(worker.jobs.single.step, 1);
    await respond(VoxelRendererConfig.defaults.meshBudgetBytes + 1);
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
    await respond(VoxelRendererConfig.defaults.meshBudgetBytes + 1);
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
    worker.pending.last.complete([SizedPart(VoxelRendererConfig.defaults.meshBudgetBytes + 1)]);
    await tester.pump();
    tick();
    expect(worker.jobs.last.step, 2);
    worker.pending.last.complete([SizedPart(VoxelRendererConfig.defaults.meshBudgetBytes ~/ 4)]);
    await tester.pump();
    tick();
    tick();
    await tester.pump(const Duration(minutes: 1));
    tick();
    expect(worker.jobs, hasLength(2));
    expect(renderer.root.children, hasLength(1));
  });

  test('rounded detail is capped at sixteen', () async {
    renderer.setDetailStep(32);
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    tick();
    expect(worker.jobs.single.step, 16);
    await finish([]);
    tick();
    renderer.setShape(const VoxelBlockShape());
    tick();
    expect(worker.jobs.last.step, 32);
  });

  test('surface shading is uniform-only while physical mode expires old jobs', () async {
    final material = TestMaterial();
    renderer.dispose();
    renderer = VoxelRenderer(
      model: VoxelModel(width: 1, height: 1, depth: 1)..setBlock(0, 0, 0, 0xFFFF0000),
      worker: worker,
      geometry: factory,
      material: material,
      onError: (e) => fail('$e'),
      onWorkAvailable: () {},
      shape: const VoxelBlockShape(cubeCornerRadius: 2.5),
    );
    renderer.setVisibilityEnabled(false);
    tick();
    expect(worker.jobs.single.rounded, isTrue);
    renderer.setShape(const VoxelBlockShape());
    renderer.setRoundingShading(true);
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(worker.jobs.last.rounded, isFalse);
    expect(renderer.root.children, isEmpty);
    for (final enabled in [false, true, false]) {
      renderer.setRoundingShading(enabled);
      expect(material.parameters.floats['rounded_surface'], enabled ? 1 : 0);
    }
    await finish([testMeshPart(VoxelMeshKind.faces)]);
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
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    expect(worker.jobs.length, 2);
    expect(worker.jobs.last.rounded, isTrue);
    await finish([testMeshPart(VoxelMeshKind.roundedCubes), testMeshPart(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created.length, 1);
    expect(renderer.root.children, isEmpty);
    renderer.setShape(const VoxelBlockShape());
    tick();
    expect(worker.jobs.length, 3);
    expect(worker.jobs.last.rounded, isFalse);
    expect(renderer.root.children, isEmpty);
    await finish([testMeshPart(VoxelMeshKind.faces)]);
    tick();
    tick();
    expect(
      renderer.root.children.single.children.single.mesh!.primitives.single.geometry,
      isA<TestGeometry>().having((g) => g.kind, 'kind', VoxelMeshKind.faces),
    );
  });
  test('positive radius updates pending staged and resident geometry without jobs', () async {
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1));
    tick();
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 2));
    await finish([testMeshPart(VoxelMeshKind.roundedCubes), testMeshPart(VoxelMeshKind.roundedCubes)]);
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
  test('roundedCubes attaches 36-index shadow proxy selector', () async {
    factory.createMicros = 0;
    renderer.setShape(const VoxelBlockShape(cubeCornerRadius: 1.8));
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes), testMeshPart(VoxelMeshKind.faces)]);
    tick();

    final regionNode = renderer.root.children.single;
    expect(regionNode.children, hasLength(2));
    expect(regionNode.children[0].shadowCastingMode, ShadowCastingMode.on);
    expect(regionNode.children[1].shadowCastingMode, ShadowCastingMode.on);

    final roundedPrimitive = regionNode.children[0].mesh!.primitives.single;
    final roundedGeometry = roundedPrimitive.geometry as TestGeometry;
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
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created, hasLength(1));
    expect(factory.released, isEmpty);
    final firstInstalled = factory.created.single;

    // Remeshing the same region releases the superseded resident geometry immediately,
    // without releasing the newly installed replacement!
    renderer.model.setBlock(0, 0, 0, 0xFF00FF00);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes)]);
    tick();
    expect(factory.created, hasLength(2));
    expect(factory.released, [same(firstInstalled)]);
    final secondInstalled = factory.created.last;

    // A multi-part upload cancelled mid-slice releases its partially uploaded part.
    factory.createMicros = 3000;
    renderer.model.setBlock(0, 0, 0, 0xFF0000FF);
    renderer.invalidate(const VoxelChange(chunks: {(x: 0, y: 0, z: 0)}, cells: [(x: 0, y: 0, z: 0)]));
    tick();
    await finish([testMeshPart(VoxelMeshKind.roundedCubes), testMeshPart(VoxelMeshKind.faces)]);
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
