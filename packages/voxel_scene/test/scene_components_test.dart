import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_scene/voxel_scene.dart';

import 'fixtures/voxel_renderer_test_harness.dart';

final class _FakeBoxSource implements VoxelBoxMeshSource {
  _FakeBoxSource(this.voxels, {this.scale = 1.0, Vector3? origin}) : origin = origin ?? Vector3.zero();

  @override
  final Map<IVec3, Vector3> voxels;

  @override
  final double scale;

  @override
  final Vector3 origin;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('NodeBody', () {
    test('syncNode snaps on first sync or snap:true, glides otherwise, and exits early when still', () {
      final body = NodeBody()..position = Vector3(4, 5, 6);

      // First sync always snaps from == to and marks _drawnStill.
      body.syncNode(yaw: 0.5, pitch: 0.2);
      expect(body.drawnPosition, Vector3(4, 5, 6));
      expect(body.node.localTransform.getTranslation(), Vector3(4, 5, 6));

      // Moving without beginStep leaves _from at (4, 5, 6), so drawNode(0.5) interpolates halfway.
      body.syncNode(at: Vector3(8, 9, 10), yaw: 1.5, pitch: -0.2);
      expect(body.drawnPosition, Vector3(8, 9, 10));
      body.drawNode(0.5);
      expect(body.drawnPosition.x, closeTo(6.0, 1e-6));
      expect(body.drawnPosition.y, closeTo(7.0, 1e-6));
      expect(body.drawnPosition.z, closeTo(8.0, 1e-6));

      // beginStep locks the previous target as the new start pose.
      body.beginStep();
      body.syncNode(at: Vector3(12, 9, 10));
      body.drawNode(0.25);
      expect(body.drawnPosition.x, closeTo(9.0, 1e-6));
      body.drawNode(1.0);
      expect(body.drawnPosition.x, closeTo(12.0, 1e-6));

      // Once beginStep + syncNode establish from == to, _drawnStill skips further matrix writes.
      body.beginStep();
      body.syncNode(at: Vector3(12, 9, 10));
      body.node.localTransform = Matrix4.translationValues(99, 99, 99);
      body.drawNode(0.5);
      expect(body.node.localTransform.getTranslation(), Vector3(99, 99, 99));

      // Explicit snap:true overrides previous pose immediately.
      body.beginStep();
      body.syncNode(at: Vector3(-2, 3, 4), yaw: math.pi, snap: true);
      body.drawNode(0.1);
      expect(body.drawnPosition, Vector3(-2, 3, 4));
    });
  });

  group('SelectionOutline', () {
    test('show/hide toggles visibility, reuses cached mesh for equal size, and rebuilds on new size', () {
      var buildCount = 0;
      final outline = SelectionOutline(
        buildGeometry: (boxes) {
          buildCount++;
          expect(boxes, hasLength(12));
          return TestGeometry(0, VoxelMeshKind.faces);
        },
      );
      expect(outline.visible, isFalse);
      expect(outline.box, isNull);

      const unitA = CollisionBox(1, 2, 3, 2, 3, 4);
      outline.show(unitA);
      expect(outline.visible, isTrue);
      expect(outline.box, unitA);
      expect(outline.node.position, Vector3(1, 2, 3));
      expect(buildCount, 1);
      final meshUnit = outline.node.mesh;
      expect(meshUnit, isNotNull);

      // Equal size at another position reuses the same Mesh instance without rebuilding.
      const unitB = CollisionBox(10, 20, 30, 11, 21, 31);
      outline.show(unitB);
      expect(outline.node.position, Vector3(10, 20, 30));
      expect(outline.node.mesh, same(meshUnit));
      expect(buildCount, 1);

      // Different size builds a distinct Mesh, and switching back reuses the cached unit Mesh.
      const slab = CollisionBox(0, 0, 0, 1, 0.5, 1);
      outline.show(slab);
      expect(buildCount, 2);
      final meshSlab = outline.node.mesh;
      expect(meshSlab, isNotNull);
      expect(meshSlab, isNot(same(meshUnit)));

      outline.show(unitA);
      expect(outline.node.mesh, same(meshUnit));
      expect(buildCount, 2);

      outline.hide();
      expect(outline.visible, isFalse);
      expect(outline.box, isNull);
    });
  });

  group('ItemMesh', () {
    test('caches ItemMesh instance per VoxelBoxMeshSource', () {
      final sourceA = _FakeBoxSource({const IVec3(0, 0, 0): Vector3(1, 0.5, 0.25)});
      final sourceB = _FakeBoxSource({const IVec3(0, 0, 0): Vector3(0.25, 0.5, 1)}, scale: 0.5);

      final itemA1 = ItemMesh.of(sourceA);
      final itemA2 = ItemMesh.of(sourceA);
      final itemB = ItemMesh.of(sourceB);

      expect(itemA1, same(itemA2));
      expect(itemA1, isNot(same(itemB)));
      expect(itemA1.model, same(sourceA));
    });
  });

  group('VoxelMaterial', () {
    test('standard creates PhysicallyBasedMaterial with expected defaults and custom values', () {
      final standard = VoxelMaterial.standard();
      expect(standard, isA<PhysicallyBasedMaterial>());
      expect(standard.roughnessFactor, 0.5);
      expect(standard.metallicFactor, 0.0);
      expect(standard.specular, 0.5);

      final custom = VoxelMaterial.standard(roughness: 0.8, metallic: 0.2, specular: 0.1);
      expect(custom.roughnessFactor, 0.8);
      expect(custom.metallicFactor, 0.2);
      expect(custom.specular, 0.1);

      expect(VoxelMaterial.isRoundingShadingSupported(standard), isFalse);
      // No-op on standard PBR materials.
      VoxelMaterial.setRoundingShading(standard, true);

      final preprocessed = TestMaterial();
      expect(VoxelMaterial.isRoundingShadingSupported(preprocessed), isTrue);
      VoxelMaterial.setRoundingShading(preprocessed, true);
      expect(preprocessed.parameters.floats[VoxelMaterial.roundedSurfaceParameter], 1.0);
      VoxelMaterial.setRoundingShading(preprocessed, false);
      expect(preprocessed.parameters.floats[VoxelMaterial.roundedSurfaceParameter], 0.0);

      final renderer = VoxelRenderer(
        model: VoxelModel(width: 1, height: 1, depth: 1)..setBlock(0, 0, 0, 0xFFFF0000),
        worker: TestWorker(),
        geometry: TestGeometryFactory(),
        material: standard,
        onError: (e) => fail('$e'),
        onWorkAvailable: () {},
      );
      addTearDown(renderer.dispose);
      expect(renderer.material, same(standard));
      renderer.setRoundingShading(true);
      expect(renderer.roundingShading, isTrue);
    });
  });

  group('Haze, DebrisParticles, WeatherParticles, StillSky, DayNightSky, RenderSizeWatch', () {
    test('Haze applies exponential fog and respects followsSky', () {
      const fixed = Haze(0xFF8000, 0.25);
      expect(fixed.colorAt(0.0), equals(fixed.colorAt(1.0)));

      const tinted = Haze(0x804020, 0.1, followsSky: true);
      final dark = tinted.colorAt(0.0);
      final bright = tinted.colorAt(1.0);
      expect(dark.x, closeTo(bright.x * 0.25, 1e-6));

      final fog = Fog();
      tinted.applyTo(fog, 0.5);
      expect(fog.mode, FogMode.exponential);
      expect(fog.density, 0.1);
      expect(fog.start, 0.0);
    });

    test('DebrisParticles enforces capacity bounds and updates particle velocities', () {
      final debris = DebrisParticles(capacity: 4, seed: 3);
      expect(debris.burst(Vector3(1, 2, 3), Vector3(0.5, 0.5, 0.5), count: 3, speed: 1.5), 3);
      expect(debris.system.storage.aliveCount, 3);
      expect(debris.burst(Vector3.zero(), Vector3(1, 1, 1), count: 5), 1);
      expect(debris.system.storage.aliveCount, 4);
    });

    test('WeatherParticles update validates shares, moves emitter box, and toggles node visibility', () {
      final weather = WeatherParticles(drops: 40, flakes: 20, attachEmitters: false);
      expect(() => weather.update(Vector3.zero(), rainShare: -0.1, snowShare: 0.0), throwsArgumentError);
      expect(() => weather.update(Vector3.zero(), rainShare: 0.0, snowShare: 1.1), throwsArgumentError);

      weather.update(Vector3(10, 20, 30), rainShare: 0.5, snowShare: 0.0);
      expect(weather.node.position, Vector3(10, 20 + WeatherParticles.height, 30));
      expect(weather.rain.spawner.rate, closeTo(WeatherParticles.rainSystem(40).spawner.rate * 0.5, 1e-6));
      expect(weather.snow.spawner.rate, 0.0);
      expect(weather.node.children[0].visible, isTrue);
      expect(weather.node.children[1].visible, isFalse);

      weather.update(Vector3.zero(), rainShare: 0.0, snowShare: 1.0);
      expect(weather.node.children[0].visible, isFalse);
      expect(weather.node.children[1].visible, isTrue);
    });

    test('StillSky defaults ground to horizon and SkyLook.still omits sun', () {
      const sky = StillSky(zenith: 0x102030, horizon: 0x405060, ambient: 0x8090A0);
      expect(sky.ground, 0x405060);
      final look = SkyLook.still(sky);
      expect(look.sunIntensity, 0.0);
      expect(look.sunDirection, Vector3(0, 1, 0));
      expect(look.fogReach, 1.0);
    });

    test('DayNightSky.fogBand clamps edge band and SkyLook quantizes sun steps across day/night', () {
      expect(DayNightSky.fogBand(20.0), 4.0);
      expect(DayNightSky.fogBand(100.0), 10.0);
      expect(DayNightSky.fogBand(1000.0), 64.0);

      final steppedA = SkyLook.at(0.5, sunStep: 0.2);
      final steppedB = SkyLook.at(0.501, sunStep: 0.2);
      expect(steppedA.sunDirection, equals(steppedB.sunDirection));

      final noon = SkyLook.at(0.5);
      final midnight = SkyLook.at(0.0);
      expect(noon.sunDirection.y, greaterThan(0.0));
      expect(midnight.sunDirection.y, greaterThan(0.0)); // Moon direction stays above horizon.
      expect(noon.skyLight, closeTo(1.0, 1e-6));
      expect(midnight.skyLight, closeTo(0.35, 1e-6));
    });

    test('RenderSizeWatch detects changes in region, pixelRatio, renderScale, and viewports', () {
      final watch = RenderSizeWatch();
      final view = RenderView(camera: PerspectiveCamera(), viewport: const ui.Rect.fromLTWH(0, 0, 100, 100));

      expect(
        watch.changed([view], region: const ui.Rect.fromLTWH(0, 0, 100, 100), pixelRatio: 2.0, renderScale: 1.0),
        isTrue,
      );
      expect(
        watch.changed([view], region: const ui.Rect.fromLTWH(0, 0, 100, 100), pixelRatio: 2.0, renderScale: 1.0),
        isFalse,
      );

      // Render scale change triggers true, then false on repeat.
      expect(
        watch.changed([view], region: const ui.Rect.fromLTWH(0, 0, 100, 100), pixelRatio: 2.0, renderScale: 0.75),
        isTrue,
      );
      expect(
        watch.changed([view], region: const ui.Rect.fromLTWH(0, 0, 100, 100), pixelRatio: 2.0, renderScale: 0.75),
        isFalse,
      );

      // Pixel ratio change triggers true.
      expect(
        watch.changed([view], region: const ui.Rect.fromLTWH(0, 0, 100, 100), pixelRatio: 3.0, renderScale: 0.75),
        isTrue,
      );

      // View viewport change triggers true.
      view.viewport = const ui.Rect.fromLTWH(0, 0, 200, 100);
      expect(
        watch.changed([view], region: const ui.Rect.fromLTWH(0, 0, 100, 100), pixelRatio: 3.0, renderScale: 0.75),
        isTrue,
      );
    });
  });
}
