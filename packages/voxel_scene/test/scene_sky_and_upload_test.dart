import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_scene/src/board/voxel_region_heap.dart';
import 'package:voxel_scene/src/board/voxel_renderer_profile.dart';
import 'package:voxel_scene/src/board/voxel_upload_queue.dart';
import 'package:voxel_scene/voxel_scene.dart';

import 'fixtures/voxel_renderer_test_harness.dart';

void main() {
  group('SkyLook, Haze, and DayNightSky', () {
    test('SkyLook validates weather bounds and darkens/shortens fog under overcast', () {
      expect(() => SkyLook.at(0.5, overcast: -0.01), throwsArgumentError);
      expect(() => SkyLook.at(0.5, overcast: 1.01), throwsArgumentError);
      expect(() => SkyLook.at(0.5, overcast: double.nan), throwsArgumentError);
      expect(() => SkyLook.at(0.5, flash: -0.1), throwsArgumentError);
      expect(() => SkyLook.at(0.5, flash: 1.1), throwsArgumentError);
      expect(() => SkyLook.at(0.5, flash: double.nan), throwsArgumentError);

      final noonClear = SkyLook.at(0.5);
      final midnight = SkyLook.at(0.0);
      final noonCloudy = SkyLook.at(0.5, overcast: 1.0);
      final noonFlash = SkyLook.at(0.5, overcast: 1.0, flash: 1.0);

      expect(noonClear.skyLight, greaterThan(midnight.skyLight));
      expect(noonClear.skyLight, greaterThan(noonCloudy.skyLight));
      expect(noonCloudy.fogReach, lessThan(noonClear.fogReach));
      expect(noonFlash.sunIntensity, greaterThan(noonCloudy.sunIntensity));
      expect(noonClear.sunDirection.length, closeTo(1.0, 1e-6));

      final still = SkyLook.still(
        const StillSky(zenith: 0x330000, horizon: 0x660000, ground: 0x220000, ambient: 0x441111, skyLight: 0.25),
      );
      expect(still.sunIntensity, 0.0);
      expect(still.skyLight, 0.25);
      expect(still.fogReach, 1.0);
    });

    test('Haze colorAt scales with skyLight only when followsSky is true and DayNightSky.fogBand clamps', () {
      const staticHaze = Haze(0x804020, 0.05);
      const waterHaze = Haze(0x804020, 0.05, followsSky: true);

      expect(staticHaze.colorAt(0.0), staticHaze.colorAt(1.0));
      expect(waterHaze.colorAt(0.0).x, closeTo(waterHaze.colorAt(1.0).x * 0.25, 1e-6));

      final fog = Fog();
      waterHaze.applyTo(fog, 0.5);
      expect(fog.mode, FogMode.exponential);
      expect(fog.density, 0.05);
      expect(fog.start, 0.0);

      expect(DayNightSky.fogBand(10.0), 4.0);
      expect(DayNightSky.fogBand(200.0), 20.0);
      expect(DayNightSky.fogBand(2000.0), 64.0);
    });
  });

  group('VoxelUploadQueue', () {
    test('enforces ready-byte backpressure, prunes stale uploads with node release, and drains within budget', () {
      final factory = TestGeometryFactory()..createMicros = 0;
      const config = VoxelRendererConfig(readyMeshBudgetBytes: 1000, uploadBudgetMicros: 50000);
      final profile = VoxelRendererProfile();
      final queue = VoxelUploadQueue(geometry: factory, config: config, profile: profile);
      addTearDown(queue.dispose);

      final r1 = VoxelRegion((x: 0, y: 0, z: 0))
        ..revision = 1
        ..needed = true
        ..inFlight = true;
      final r2 = VoxelRegion((x: 1, y: 0, z: 0))
        ..revision = 1
        ..needed = true
        ..inFlight = true;

      // First upload is always accepted even if larger than readyMeshBudgetBytes
      final u1 = VoxelUpload(r1, 1, 1, [SizedPart(1200)], 1200, 0);
      expect(queue.tryEnqueue(u1), isTrue);
      expect(queue.pendingBytes, 1200);
      expect(queue.backpressured, isFalse);

      // Second upload while queue is non-empty and over budget triggers backpressure
      final u2 = VoxelUpload(r2, 1, 1, [SizedPart(500)], 500, 0);
      expect(queue.tryEnqueue(u2), isFalse);
      expect(queue.backpressured, isTrue);
      expect(queue.backpressureDrops, 1);

      // Prune stale upload (revision bumped) -> clears backpressure & invokes onRetry
      r1.revision = 2;
      final retried = <VoxelRegion>[];
      queue.pruneStale(isValid: (u) => u.region.revision == u.revision, onRetry: retried.add);
      expect(queue.isEmpty, isTrue);
      expect(queue.pendingBytes, 0);
      expect(queue.backpressured, isFalse);
      expect(retried, [r1]);

      // Enqueue valid upload and drain to commit
      final u3 = VoxelUpload(r2, 1, 1, [testMeshPart(VoxelMeshKind.faces)], 256, 0);
      expect(queue.tryEnqueue(u3), isTrue);
      final committed = <VoxelUpload>[];
      queue.drain(
        isFailed: () => false,
        isValid: (_) => true,
        admit: (_) => true,
        residentBytes: () => 0,
        buildPartNode: (p) => Node(mesh: Mesh(factory.create(p), TestMaterial())),
        commitRegion: committed.add,
        onRetry: (_) {},
      );
      expect(committed, [u3]);
      expect(queue.isEmpty, isTrue);
      expect(queue.pendingBytes, 0);
      expect(factory.created.length, 1);
    });
  });

  group('NodeBody, DebrisParticles, and WeatherParticles', () {
    test('NodeBody interpolates between steps and snaps immediately when requested', () {
      final body = NodeBody()..position = Vector3(0, 0, 0);
      body.syncNode(yaw: 0.0);
      expect(body.drawnPosition.x, closeTo(0.0, 1e-6));

      body.beginStep();
      body.position = Vector3(10, 4, 0);
      body.syncNode(yaw: 1.0);
      body.drawNode(0.5);
      expect(body.drawnPosition.x, closeTo(5.0, 1e-6));
      expect(body.drawnPosition.y, closeTo(2.0, 1e-6));

      body.syncNode(at: Vector3(20, 0, 0), snap: true);
      body.drawNode(0.25);
      expect(body.drawnPosition.x, closeTo(20.0, 1e-6));
    });

    test('DebrisParticles validates count, respects capacity cap, and WeatherParticles validates positive counts', () {
      final debris = DebrisParticles(capacity: 5, seed: 7);
      expect(() => debris.burst(Vector3.zero(), Vector3(1, 0, 0), count: 0), throwsArgumentError);
      expect(() => debris.burst(Vector3.zero(), Vector3(1, 0, 0), count: -3), throwsArgumentError);
      expect(debris.burst(Vector3.zero(), Vector3(1, 1, 1), count: 3), 3);
      // Only 2 slots remain in a pool of 5
      expect(debris.burst(Vector3.zero(), Vector3(1, 1, 1), count: 10), 2);

      expect(() => WeatherParticles.rainSystem(0), throwsArgumentError);
      expect(() => WeatherParticles.snowSystem(-1), throwsArgumentError);
      final rain = WeatherParticles.rainSystem(20);
      final snow = WeatherParticles.snowSystem(10);
      expect(rain.spawner.rate, greaterThan(snow.spawner.rate));
      expect(snow.spawner.rate, greaterThan(0.0));
    });
  });
}
