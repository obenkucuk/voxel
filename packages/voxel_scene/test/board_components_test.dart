import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_scene/src/board/voxel_cold_cache.dart';
import 'package:voxel_scene/src/board/voxel_lod_recovery.dart';
import 'package:voxel_scene/src/board/voxel_mesh_dispatcher.dart';
import 'package:voxel_scene/src/board/voxel_region_heap.dart';
import 'package:voxel_scene/src/board/voxel_renderer_config.dart';
import 'package:voxel_scene/src/board/voxel_renderer_profile.dart';
import 'package:voxel_scene/src/board/voxel_upload_queue.dart';

import 'fixtures/voxel_renderer_test_harness.dart';

void main() {
  group('VoxelColdCache', () {
    test('enforces small-cache caps, LRU oldest-first under pressure, and grace-window expiry', () {
      const config = VoxelRendererConfig(
        highMeshBudgetBytes: 10000,
        lowMeshBudgetBytes: 10000,
        smallMeshBytes: 1000,
        smallCacheBytes: 1500,
        smallCacheRegions: 2,
        coldGraceSeconds: 2.0,
      );
      final cache = VoxelColdCache(config: config);
      addTearDown(cache.dispose);

      VoxelRegion makeRegion(int x, int bytes) => VoxelRegion((x: x, y: 0, z: 0))
        ..node = Node()
        ..bytes = bytes;

      // Region without node is ignored
      final emptyRegion = VoxelRegion((x: 99, y: 0, z: 0))..bytes = 500;
      cache.markCold(emptyRegion, 0.0);
      expect(cache.totalRegions, 0);

      // 3 small regions exceed smallCacheRegions=2 -> oldest evicted first
      final s1 = makeRegion(1, 400);
      final s2 = makeRegion(2, 400);
      final s3 = makeRegion(3, 400);
      cache.markCold(s1, 1.0);
      cache.markCold(s1, 9.0); // idempotent: keeps original timestamp
      cache.markCold(s2, 2.0);
      cache.markCold(s3, 3.0);
      expect(cache.smallRegions, 3);
      expect(cache.smallBytes, 1200);

      var resident = 1200;
      final evicted = <VoxelRegion>[];
      void evict(VoxelRegion r) {
        cache.remove(r);
        resident -= r.bytes;
        evicted.add(r);
      }

      cache.trim(nowSeconds: 3.0, residentBytes: () => resident, onEvict: evict, onExpiryTick: () {});
      expect(evicted, [s1]);
      expect(cache.smallRegions, 2);
      expect(cache.smallBytes, 800);

      // Large cold region expires after coldGraceSeconds
      final big = makeRegion(4, 5000);
      resident += big.bytes;
      cache.markCold(big, 3.0);
      cache.trim(nowSeconds: 4.5, residentBytes: () => resident, onEvict: evict, onExpiryTick: () {});
      expect(evicted, [s1]); // still within grace window
      cache.trim(nowSeconds: 5.1, residentBytes: () => resident, onEvict: evict, onExpiryTick: () {});
      expect(evicted, [s1, big]);
      expect(cache.evictions, 2);
    });
  });

  group('VoxelLodRecovery', () {
    test(
      'caps bias at 5, latches failed recovery probes, and clears latch on geometry edit or halving memory',
      () async {
        const config = VoxelRendererConfig(
          highMeshBudgetBytes: 8000,
          lowMeshBudgetBytes: 8000,
          lodRecoveryDelay: Duration(milliseconds: 5),
        );
        final lod = VoxelLodRecovery(config: config);
        addTearDown(lod.dispose);

        for (var i = 0; i < 10; i++) {
          lod.onPressure();
        }
        expect(lod.bias, 5);

        // Forced step blocks recovery scheduling
        var probes = 0;
        lod.update(settled: true, hasForcedStep: true, residentBytes: 100, onProbeReady: () => probes++);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        expect(probes, 0);

        // Quiet headroom (< 8000/8 = 1000) schedules recovery probe
        lod.update(settled: true, hasForcedStep: false, residentBytes: 500, onProbeReady: () => probes++);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        expect(probes, 1);
        expect(lod.consumeReadyProbe(settled: true, hasForcedStep: false, residentBytes: 500), isTrue);
        expect(lod.bias, 4);

        // Pressure during recovery latches _blocked
        lod.onPressure();
        expect(lod.bias, 5);
        lod.update(settled: true, hasForcedStep: false, residentBytes: 500, onProbeReady: () => probes++);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        expect(probes, 1); // blocked at 500 bytes

        // Halving resident bytes (< 250) unlocks the latch
        lod.update(settled: true, hasForcedStep: false, residentBytes: 200, onProbeReady: () => probes++);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        expect(probes, 2);

        // Geometry edit also clears latch immediately
        lod.consumeReadyProbe(settled: true, hasForcedStep: false, residentBytes: 200);
        lod.onPressure();
        lod.onGeometryEdited();
        lod.update(settled: true, hasForcedStep: false, residentBytes: 500, onProbeReady: () => probes++);
        await Future<void>.delayed(const Duration(milliseconds: 15));
        expect(probes, 3);
      },
    );
  });

  group('VoxelRegionHeap', () {
    test('pops lowest priority first, updates in place on re-put, and removes cleanly', () {
      final heap = VoxelRegionHeap();
      expect(heap.pop(), isNull);

      final a = VoxelRegion((x: 0, y: 0, z: 0))..priority = 30;
      final b = VoxelRegion((x: 1, y: 0, z: 0))..priority = 10;
      final c = VoxelRegion((x: 2, y: 0, z: 0))..priority = 20;
      heap.put(a);
      heap.put(b);
      heap.put(c);

      // Lower a's priority below b and re-put
      a.priority = 5;
      heap.put(a);
      heap.remove(c);

      expect(heap.pop(), same(a));
      expect(heap.pop(), same(b));
      expect(heap.pop(), isNull);
    });
  });

  group('VoxelMeshDispatcher', () {
    test('defers coalesced edits, tracks stale discards, and forwards worker errors', () async {
      final model = VoxelModel(width: 16, height: 16, depth: 16)..setBlock(0, 0, 0, 0xFFFF0000);
      final worker = TestWorker();
      final factory = TestGeometryFactory()..createMicros = 0;
      const config = VoxelRendererConfig();
      final profile = VoxelRendererProfile();
      final queue = VoxelRegionHeap();
      final uploads = VoxelUploadQueue(geometry: factory, config: config, profile: profile);
      final clock = Stopwatch()..start();
      addTearDown(() {
        clock.stop();
        uploads.dispose();
      });

      final dispatcher = VoxelMeshDispatcher(
        model: model,
        worker: worker,
        renderColors: const {},
        editCoalesceInterval: const Duration(seconds: 10),
        config: config,
        profile: profile,
        queue: queue,
        uploads: uploads,
        clock: clock,
      );

      final region = VoxelRegion((x: 0, y: 0, z: 0))
        ..revision = 1
        ..step = 1
        ..renderedStep = 1
        ..needed = true
        ..dirty = true
        ..lastDispatchedMicros = clock.elapsedMicroseconds;
      queue.put(region);

      var workCalls = 0;
      Object? caughtError;
      void dispatch() => dispatcher.dispatchNext(
        isStopped: () => false,
        canDispatch: () => true,
        isActiveRegion: (r) => identical(r, region),
        isRounded: () => false,
        onBeforeDispatch: () {},
        isValidUpload: (u) => u.region.revision == u.revision,
        admitUpload: (_) => true,
        onRetryRegion: queue.put,
        onWorkAvailable: () => workCalls++,
        onWorkerError: (e) => caughtError = e,
      );

      // Recently dispatched same-step region is deferred by editCoalesceInterval
      dispatch();
      expect(worker.jobs, isEmpty);
      expect(queue.isEmpty, isFalse);

      // Clear lastDispatchedMicros -> dispatches job; bump revision before reply -> counted as discarded
      region.lastDispatchedMicros = 0;
      dispatch();
      expect(worker.jobs.length, 1);
      expect(dispatcher.inFlightJobs, 1);

      region.revision = 2;
      worker.pending.first.complete(const []);
      await Future<void>.delayed(Duration.zero);
      expect(dispatcher.discardedJobs, 1);
      expect(workCalls, greaterThan(0));

      // Worker error on next job forwards to onWorkerError and clears inFlight state
      region.lastDispatchedMicros = 0;
      dispatch();
      worker.pending.last.completeError(StateError('boom'));
      await Future<void>.delayed(Duration.zero);
      expect(caughtError, isA<StateError>());
      expect(dispatcher.inFlightJobs, 0);
      expect(region.inFlight, isFalse);
    });
  });
}
