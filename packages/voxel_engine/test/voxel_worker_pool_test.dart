import 'dart:isolate';
import 'dart:typed_data';

import 'package:voxel_engine/src/core/voxel_chunk.dart';
import 'package:voxel_engine/src/core/voxel_mask_grid.dart';
import 'package:voxel_engine/src/meshing/voxel_mesh_types.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/worker/voxel_task.dart';
import 'package:voxel_engine/src/worker/voxel_worker_buffers_native.dart' as native;
import 'package:voxel_engine/src/worker/voxel_worker_buffers_web.dart' as web;
import 'package:voxel_engine/src/worker/voxel_worker_pool.dart';
import 'package:test/test.dart';

VoxelMeshJob job(VoxelModel model) => VoxelMeshJob(
  region: (x: 0, y: 0, z: 0),
  chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
  width: model.width,
  height: model.height,
  depth: model.depth,
  rounded: true,
);

List<Object> records(List<VoxelMeshPart> parts) => [
  for (final part in parts) [part.kind, part.records.toList()],
];

void main() {
  test('shutdown during startup terminates late worker arrivals', () async {
    final pool = VoxelWorkerPool();
    final starting = pool.start();
    final failed = expectLater(starting, throwsStateError);
    pool.dispose();
    await failed;
    expect(pool.measurementStats['poolReady'], false);
    expect(pool.measurementStats['poolWorkerCount'], 0);
    expect(pool.acquire, throwsStateError);
  });

  test('warm pool reuses two threads across closed and concurrent scenes', () async {
    final pool = VoxelWorkerPool();
    addTearDown(pool.dispose);
    await pool.start();
    expect(pool.measurementStats['poolWorkersStarted'], 2);
    final models = [
      for (var i = 0; i < 4; i++) VoxelModel(width: 4, height: 4, depth: 4)..setBlock(i, 0, 0, 0xff000011 + i),
    ];
    for (var turn = 0; turn < 3; turn++) {
      final sessions = [for (var i = 0; i < 4; i++) pool.acquire()];
      for (var edit = 0; edit < 3; edit++) {
        final expected = [for (final model in models) records(meshVoxelRegion(job(model)))];
        final tasks = [for (var i = 0; i < models.length; i++) sessions[i].mesh(job(models[i]))];
        // Queued jobs must retain their original snapshot on either worker.
        for (final model in models) {
          model.setBlock(edit, 1, 0, 0xff22aa33);
        }
        final results = await Future.wait(tasks);
        for (var i = 0; i < results.length; i++) {
          expect(records(results[i]), expected[i]);
        }
      }
      for (final session in sessions) {
        session.dispose();
      }
      await pool.drainReleasedSessions();
      expect(await pool.inspectWorkers(), everyElement({'sessions': 0, 'cachedChunks': 0}));
      expect(pool.measurementStats['poolWorkerCount'], 2);
      expect(pool.measurementStats['poolWorkersStarted'], 2);
    }
  });

  test('one scene can use both workers and transfer each cache independently', () async {
    final pool = VoxelWorkerPool();
    addTearDown(pool.dispose);
    await pool.start();
    final session = pool.acquire();
    final model = VoxelModel(width: 8, height: 8, depth: 8)..fillLayer(0, 0xffaabbcc);
    for (var i = 0; i < 3; i++) {
      final expected = records(meshVoxelRegion(job(model)));
      final result = await Future.wait([session.mesh(job(model)), session.mesh(job(model))]);
      expect(result.map(records), [expected, expected]);
    }
    expect(session.measurementStats['workerJobsCompleted'], 6);
    expect(session.measurementStats['workerInputCacheHits'], greaterThan(0));
    expect(await pool.inspectWorkers(), everyElement({'sessions': 1, 'cachedChunks': 1}));
    session.dispose();
    await session.released;
    expect(await pool.inspectWorkers(), everyElement({'sessions': 0, 'cachedChunks': 0}));
  });

  test('closing a queued scene cancels its results without stopping other scenes', () async {
    final pool = VoxelWorkerPool(workerCount: 1);
    addTearDown(pool.dispose);
    await pool.start();
    final first = pool.acquire(), closing = pool.acquire();
    final model = VoxelModel(width: 8, height: 8, depth: 8)..fillLayer(0, 0xffffffff);
    final keep = first.mesh(job(model));
    final pending = closing.mesh(job(model));
    final canceled = expectLater(pending, throwsStateError);
    closing.dispose();
    await canceled;
    expect(records(await keep), records(meshVoxelRegion(job(model))));
    await closing.released;
    first.dispose();
    await first.released;
    expect(await pool.inspectWorkers(), [
      {'sessions': 0, 'cachedChunks': 0},
    ]);
    final next = pool.acquire();
    expect(records(await next.mesh(job(model))), records(meshVoxelRegion(job(model))));
    next.dispose();
    await next.released;
    expect(pool.measurementStats['poolWorkersStarted'], 1);
  });

  test('pool shutdown completes queued futures and cannot restart', () async {
    final pool = VoxelWorkerPool();
    await pool.start();
    final session = pool.acquire();
    final model = VoxelModel(width: 2, height: 2, depth: 2)..setBlock(0, 0, 0, 1);
    final pending = session.mesh(job(model));
    final canceled = expectLater(pending, throwsStateError);
    pool.dispose();
    await canceled;
    await session.released;
    expect(pool.acquire, throwsStateError);
    await expectLater(pool.start(), throwsStateError);
    pool.dispose();
  });

  test('web asset marshaling preserves chunk and sparse cell order and revisions', () {
    final model = VoxelModel(width: 40, height: 4, depth: 4)
      ..setBlock(33, 1, 1, 0xff000001)
      ..setBlock(3, 1, 1, 0xff000002)
      ..setBlock(1, 1, 1, 0xff000003);
    final copy = web.unpackModel(web.packModel(model));
    expect(copy.chunkKeys.toList(), model.chunkKeys.toList());
    expect(copy.revision, model.revision);
    expect(copy.durabilityRevision, model.durabilityRevision);
    for (final key in model.chunkKeys) {
      expect(copy.blocksInChunk(key).toList(), model.blocksInChunk(key).toList());
      expect((copy.chunkReader(key) as VoxelChunk).revision, (model.chunkReader(key) as VoxelChunk).revision);
    }
    final source = Uint8List.fromList([1, 2, 3]);
    final packed = web.unpackBytes(web.packBytes(source));
    packed[0] = 99;
    expect(source[0], 1);
  });

  test('scanVisibility handles live palette chunks shrinking below 48 blocks without crashing', () async {
    final pool = VoxelWorkerPool();
    addTearDown(pool.dispose);
    await pool.start();

    const purple = 0xFFB975FF;
    const yellow = 0xFFFFB400;
    final model = VoxelModel(width: 16, height: 16, depth: 16);
    // Fill 60 blocks (30 purple at z=1 covering 30 yellow at z=0) -> palette storage mode.
    for (var i = 0; i < 30; i++) {
      final x = i % 6;
      final y = i ~/ 6;
      model.setBlock(x, y, 0, yellow);
      model.setBlock(x, y, 1, purple);
    }
    expect(model.blockCount, 60);
    expect((model.chunkReader((x: 0, y: 0, z: 0)) as VoxelChunk).storageMode, VoxelStorageMode.palette);

    Future<VisibilityScanResult> scanFront() => pool.scanVisibility(
      model: model,
      resolution: 12,
      ox: 0.5,
      oy: 0.5,
      oz: 10.0,
      dx: 0.0,
      dy: 0.0,
      dz: -1.0,
      sx: 0.5,
      sy: 0.0,
      sz: 0.0,
      ux: 0.0,
      uy: 0.5,
      uz: 0.0,
    );

    final before = await scanFront();
    expect(before.uniqueHits, isNotEmpty);

    // Destroy all 30 front purple blocks -> chunk stays in palette mode with
    // count = 30 (<= 48) and a freed palette slot.
    for (var i = 0; i < 30; i++) {
      model.setBlock(i % 6, i ~/ 6, 1, 0);
    }
    expect(model.blockCount, 30);
    expect((model.chunkReader((x: 0, y: 0, z: 0)) as VoxelChunk).storageMode, VoxelStorageMode.palette);

    // Must not throw FormatException('Palette'), and must expose yellow cells at z=0.
    final after = await scanFront();
    expect(after.uniqueHits, isNotEmpty);
    final exposedYellow = after.uniqueHits.any((idx) {
      const slice = 16 * 16;
      final y = idx ~/ slice;
      final rem = idx - y * slice;
      final z = rem ~/ 16;
      final x = rem - z * 16;
      return z == 0 && model.colorAt(x, y, z) == yellow;
    });
    expect(exposedYellow, isTrue);
  });

  test('disposing a session with in-flight isolate meshing drains cleanly without crashing or leaking', () async {
    final pool = VoxelWorkerPool(workerCount: 2);
    addTearDown(pool.dispose);
    await pool.start();

    final dense = VoxelModel(width: 16, height: 16, depth: 16);
    for (var z = 0; z < 16; z++) {
      for (var y = 0; y < 16; y++) {
        for (var x = 0; x < 16; x++) {
          if (((x + y + z) & 1) == 0) {
            dense.setBlock(x, y, z, 0xFF336699);
          }
        }
      }
    }

    // Run several waves where each session is disposed immediately after its mesh
    // job has been dispatched to the isolate, racing ValueTask.cancel() against
    // _Worker.mesh completion and clearSession().
    for (var round = 0; round < 4; round++) {
      final session = pool.acquire();
      final f1 = session.mesh(job(dense));
      final f2 = session.mesh(job(dense));
      // Yield briefly so at least one job starts executing on the isolate before cancel.
      await Future<void>.delayed(Duration.zero);
      final e1 = expectLater(f1, throwsStateError);
      final e2 = expectLater(f2, throwsStateError);
      session.dispose();
      await e1;
      await e2;
      await session.released;
    }

    await pool.drainReleasedSessions();
    expect(await pool.inspectWorkers(), everyElement({'sessions': 0, 'cachedChunks': 0}));

    // Subsequent sessions must continue to mesh accurately on both workers.
    final followUp = pool.acquire();
    final expected = records(meshVoxelRegion(job(dense)));
    expect(records(await followUp.mesh(job(dense))), expected);
    followUp.dispose();
    await followUp.released;
    expect(await pool.inspectWorkers(), everyElement({'sessions': 0, 'cachedChunks': 0}));
  });

  test('scanVisibility returns the revision and chunkCount encoded when execution begins', () async {
    final pool = VoxelWorkerPool(workerCount: 1);
    addTearDown(pool.dispose);
    await pool.start();

    final busyModel = VoxelModel(width: 16, height: 16, depth: 16)..fillLayer(0, 0xFFFFFFFF);
    final liveModel = VoxelModel(width: 20, height: 2, depth: 2)
      ..setBlock(0, 0, 0, 0xFFFF0000)
      ..setBlock(17, 0, 0, 0xFF00FF00);
    expect(liveModel.chunkCount, 2);

    // Queue a scan behind a busy shard 0 task.
    final first = pool.scanVisibility(
      model: busyModel,
      resolution: 60,
      ox: 0.5,
      oy: 0.5,
      oz: -10,
      dx: 0,
      dy: 0,
      dz: 1,
      sx: 0.25,
      sy: 0,
      sz: 0,
      ux: 0,
      uy: 0.25,
      uz: 0,
    );
    final queued = pool.scanVisibility(
      model: liveModel,
      resolution: 12,
      ox: 0.5,
      oy: 0.5,
      oz: -10,
      dx: 0,
      dy: 0,
      dz: 1,
      sx: 1.5,
      sy: 0,
      sz: 0,
      ux: 0,
      uy: 0.1,
      uz: 0,
    );

    // Mutate liveModel before shard 0 starts `queued`: removes the only block in chunk 2.
    liveModel.setBlock(17, 0, 0, 0);
    final expectedRevision = liveModel.revision;
    final expectedChunks = liveModel.chunkCount;
    expect(expectedChunks, 1);

    await first;
    final result = await queued;
    expect(result.modelRevision, expectedRevision);
    expect(result.chunkCount, expectedChunks);
  });

  test('native packModel/unpackModel transfers binary TransferableTypedData with order and durability', () {
    final model = VoxelModel(width: 40, height: 16, depth: 16)
      ..setBlock(33, 1, 1, 0xFF000001, durability: 7)
      ..setBlock(3, 1, 1, 0xFF000002)
      ..setBlock(1, 1, 1, 0xFF000003);
    // Erase after non-removal so revision != lastNonRemovalRevision.
    model.setBlock(3, 1, 1, 0);

    final packed = native.packModel(model);
    expect(packed, isA<TransferableTypedData>());
    final copy = native.unpackModel(packed);
    expect(copy.width, model.width);
    expect(copy.height, model.height);
    expect(copy.depth, model.depth);
    expect(copy.chunkKeys.toList(), model.chunkKeys.toList());
    expect(copy.revision, model.revision);
    expect(copy.lastNonRemovalRevision, model.lastNonRemovalRevision);
    expect(copy.durabilityRevision, model.durabilityRevision);
    expect(copy.durabilityOverrides, model.durabilityOverrides);
    for (final key in model.chunkKeys) {
      expect(copy.blocksInChunk(key).toList(), model.blocksInChunk(key).toList());
      expect((copy.chunkReader(key) as VoxelChunk).revision, (model.chunkReader(key) as VoxelChunk).revision);
    }
    expect(identical(native.unpackModel(model), model), isTrue);
  });

  test('scheduleScanVisibility accepts VoxelMaskGrid as model', () async {
    final pool = VoxelWorkerPool(workerCount: 1);
    addTearDown(pool.dispose);
    await pool.start();

    final mask = VoxelMaskGrid(width: 16, height: 16, depth: 16, cells: const [(x: 2, y: 3, z: 4), (x: 5, y: 3, z: 4)]);
    final result = await pool
        .scheduleScanVisibility(
          model: mask,
          resolution: 8,
          ox: 0.5,
          oy: 3.5,
          oz: -5.0,
          dx: 0.0,
          dy: 0.0,
          dz: 1.0,
          sx: 1.0,
          sy: 0.0,
          sz: 0.0,
          ux: 0.0,
          uy: 0.0,
          uz: 0.0,
        )
        .value;

    expect(result.chunkCount, 1);
    expect(result.uniqueHits, isNotEmpty);
    final hitCoords = result.uniqueHits.map((idx) {
      const slice = 16 * 16;
      final y = idx ~/ slice;
      final rem = idx - y * slice;
      final z = rem ~/ 16;
      final x = rem - z * 16;
      return (x: x, y: y, z: z);
    }).toSet();
    expect(hitCoords, containsAll(const [(x: 2, y: 3, z: 4), (x: 5, y: 3, z: 4)]));
  });

  test('scanVisibility handles stationary revision and solid/partial chunk edits across scans', () async {
    final pool = VoxelWorkerPool(workerCount: 1);
    addTearDown(pool.dispose);
    await pool.start();

    final model = VoxelModel(width: 32, height: 16, depth: 16);
    // Chunk (0, 0, 0): fully solid uniform chunk.
    for (var y = 0; y < 16; y++) {
      for (var z = 0; z < 16; z++) {
        for (var x = 0; x < 16; x++) {
          model.setBlock(x, y, z, 0xFFAA5500);
        }
      }
    }
    model.compact();
    expect(model.chunkReader((x: 0, y: 0, z: 0))!.isFullySolid, isTrue);
    // Chunk (1, 0, 0): partial chunk behind z=0..3.
    model.setBlock(20, 4, 2, 0xFF00AAFF);

    Future<VisibilityScanResult> scan() => pool.scanVisibility(
      model: model,
      resolution: 16,
      ox: 0.5,
      oy: 0.5,
      oz: -5.0,
      dx: 0.0,
      dy: 0.0,
      dz: 1.0,
      sx: 2.0,
      sy: 0.0,
      sz: 0.0,
      ux: 0.0,
      uy: 1.0,
      uz: 0.0,
    );

    final first = await scan();
    // Repeat scan with unchanged model revision (stationary fast path).
    final stationary = await scan();
    expect(stationary.modelRevision, first.modelRevision);
    expect(stationary.rayHits, first.rayHits);
    expect(stationary.uniqueHits, first.uniqueHits);

    // Edit solid chunk (0, 0, 0) into partial and add a block in chunk (1, 0, 0).
    model.setBlock(0, 0, 0, 0);
    model.setBlock(24, 6, 1, 0xFFFF00FF);
    final afterEdit = await scan();
    expect(afterEdit.modelRevision, model.revision);
    expect(afterEdit.rayHits, isNot(equals(first.rayHits)));

    // Remove the newly added block in partial chunk (1, 0, 0) and remove solid chunk entirely.
    for (var y = 0; y < 16; y++) {
      for (var z = 0; z < 16; z++) {
        for (var x = 0; x < 16; x++) {
          model.setBlock(x, y, z, 0);
        }
      }
    }
    final afterRemove = await scan();
    expect(afterRemove.chunkCount, 1);
    expect(afterRemove.uniqueHits.length, lessThan(afterEdit.uniqueHits.length));
  });

  test('packModel/unpackModel preserves non-monotonic chunk order across 25+ mixed-mode chunks', () {
    final model = VoxelModel(width: 96, height: 96, depth: 96);

    // 27 out-of-order chunk coordinates across a 4x4x4 chunk grid.
    final chunkOrder = <ChunkKey>[];
    for (var step = 0; step < 27; step++) {
      final idx = (step * 19 + 7) % 64;
      chunkOrder.add((x: idx & 3, y: (idx >> 2) & 3, z: (idx >> 4) & 3));
    }

    final paletteColors = <int>[0];
    final colorToPaletteIndex = <int, int>{};
    int paletteIndexFor(int color) => colorToPaletteIndex.putIfAbsent(color, () {
      paletteColors.add(color);
      return paletteColors.length - 1;
    });

    final indexedWrites = <({int x, int y, int z, int index})>[];

    for (var i = 0; i < chunkOrder.length; i++) {
      final key = chunkOrder[i];
      final ox = key.x * 16;
      final oy = key.y * 16;
      final oz = key.z * 16;
      final kind = i % 3;
      if (kind == 0) {
        // Sparse chunk (3 cells).
        for (var c = 0; c < 3; c++) {
          final color = 0xFF100000 | ((i + 1) << 8) | c;
          final x = ox + c * 2;
          final y = oy + 1;
          final z = oz + c;
          model.setBlock(x, y, z, color, durability: c == 0 ? i + 2 : null);
          indexedWrites.add((x: x, y: y, z: z, index: paletteIndexFor(color)));
        }
        expect((model.chunkReader(key) as VoxelChunk).storageMode, VoxelStorageMode.sparse);
      } else if (kind == 1) {
        // Palette chunk (64 cells, 4 colors).
        for (var c = 0; c < 64; c++) {
          final lx = c & 7;
          final lz = c >> 3;
          final color = 0xFF200000 | ((c % 4) + 1) | ((i + 1) << 8);
          final x = ox + lx;
          final y = oy;
          final z = oz + lz;
          model.setBlock(x, y, z, color, durability: c == 17 ? i + 3 : null);
          indexedWrites.add((x: x, y: y, z: z, index: paletteIndexFor(color)));
        }
        expect((model.chunkReader(key) as VoxelChunk).storageMode, VoxelStorageMode.palette);
      } else {
        // Uniform chunk (all 4096 cells).
        final color = 0xFF300000 | (i + 1);
        final pIdx = paletteIndexFor(color);
        for (var ly = 0; ly < 16; ly++) {
          for (var lz = 0; lz < 16; lz++) {
            for (var lx = 0; lx < 16; lx++) {
              final x = ox + lx;
              final y = oy + ly;
              final z = oz + lz;
              model.setBlock(x, y, z, color);
              indexedWrites.add((x: x, y: y, z: z, index: pIdx));
            }
          }
        }
        model.compactChunk(key);
        model.setDurability(ox + 5, oy + 6, oz + 7, i + 4);
        expect((model.chunkReader(key) as VoxelChunk).storageMode, VoxelStorageMode.uniform);
      }
    }

    final modelNoDur = VoxelModel.fromIndexedVoxels(
      width: 96,
      height: 96,
      depth: 96,
      palette: VoxelPalette(paletteColors),
      populate: (writer) {
        for (final w in indexedWrites) {
          writer.add(w.x, w.y, w.z, w.index);
        }
      },
    );

    expect(model.chunkKeys.toList(), chunkOrder);
    expect(modelNoDur.chunkKeys.toList(), chunkOrder);
    for (var i = 0; i < chunkOrder.length; i++) {
      final expectedMode = switch (i % 3) {
        0 => VoxelStorageMode.sparse,
        1 => VoxelStorageMode.palette,
        _ => VoxelStorageMode.uniform,
      };
      expect((modelNoDur.chunkReader(chunkOrder[i]) as VoxelChunk).storageMode, expectedMode);
    }

    final nativeCopy = native.unpackModel(native.packModel(model));
    expect(nativeCopy.chunkKeys.toList(), model.chunkKeys.toList());
    expect(nativeCopy.blocks.toList(), model.blocks.toList());
    expect(nativeCopy.durabilityOverrides, model.durabilityOverrides);
    expect(nativeCopy.revision, model.revision);
    expect(nativeCopy.lastNonRemovalRevision, model.lastNonRemovalRevision);
    expect(nativeCopy.durabilityRevision, model.durabilityRevision);

    final webCopy = web.unpackModel(web.packModel(modelNoDur));
    expect(webCopy.chunkKeys.toList(), modelNoDur.chunkKeys.toList());
    expect(webCopy.blocks.toList(), model.blocks.toList());
    expect(webCopy.revision, modelNoDur.revision);
    expect(webCopy.durabilityRevision, modelNoDur.durabilityRevision);
  });

  test('canceling a queued VoxelTask rejects .value with VoxelTaskCanceledException', () async {
    final pool = VoxelWorkerPool(workerCount: 1);
    addTearDown(pool.dispose);
    await pool.start();

    final busyModel = VoxelModel(width: 16, height: 16, depth: 16)..fillLayer(0, 0xFFFFFFFF);
    final first = pool.scheduleScanVisibility(
      model: busyModel,
      resolution: 64,
      ox: 0.5,
      oy: 0.5,
      oz: -10,
      dx: 0,
      dy: 0,
      dz: 1,
      sx: 0.25,
      sy: 0,
      sz: 0,
      ux: 0,
      uy: 0.25,
      uz: 0,
    );
    final canceledTask = pool.scheduleScanVisibility(
      model: busyModel,
      resolution: 8,
      ox: 0.5,
      oy: 0.5,
      oz: -10,
      dx: 0,
      dy: 0,
      dz: 1,
      sx: 1.0,
      sy: 0,
      sz: 0,
      ux: 0,
      uy: 1.0,
      uz: 0,
    );

    final rejected = expectLater(canceledTask.value, throwsA(isA<VoxelTaskCanceledException>()));
    canceledTask.cancel('superseded');
    expect(canceledTask.isCanceled, isTrue);

    await rejected;
    await first.value;
  });
}
