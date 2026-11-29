import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/worker.dart';

void main() {
  test('VoxelWorkerPool.board preserves 1..2 worker bounds', () {
    expect(() => VoxelWorkerPool.board(workerCount: 0), throwsArgumentError);
    expect(() => VoxelWorkerPool.board(workerCount: 3), throwsArgumentError);
    final board = VoxelWorkerPool.board(workerCount: 2);
    expect(board.workerCount, 2);
    expect(board.isStrictPinning, isFalse);
    board.dispose();
  });

  test('VoxelWorkerPool.streaming enforces strict spatial shard pinning without cross-worker hopping', () async {
    final pool = VoxelWorkerPool.streaming(meshWorkers: 4);
    expect(pool.isStrictPinning, isTrue);
    expect(pool.workerCount, 4);

    await pool.start();
    try {
      final session = pool.acquire();
      const regions = <ChunkKey>[
        (x: 0, y: 0, z: 0),
        (x: 1, y: 0, z: 0),
        (x: 2, y: 0, z: 0),
        (x: 3, y: 0, z: 0),
        (x: 0, y: 0, z: 1),
        (x: 1, y: 0, z: 1),
        (x: 2, y: 0, z: 1),
        (x: 3, y: 0, z: 1),
      ];
      ChunkKey chunkFor(ChunkKey region) => (x: region.x * 2, y: region.y * 2, z: region.z * 2);

      final chunkReader = (VoxelModel(width: 16, height: 16, depth: 16)..setBlock(1, 1, 1, 0xFF3399FF))
          .chunkReader((x: 0, y: 0, z: 0))!;
      final snapshot = (chunkReader as VoxelChunk).snapshotBytes();

      for (final region in regions) {
        final parts = await session.mesh(
          VoxelMeshJob(
            region: region,
            chunks: {chunkFor(region): chunkReader},
            width: 256,
            height: 32,
            depth: 256,
          ),
        );
        expect(parts, isNotEmpty);
      }

      session.dispose();
      await pool.drainReleasedSessions();

      // Acquire a fresh session and check repeated concurrent runs keep identical worker thread ids
      // matching shardIndexForRegion AND zero spurious misses on second wave.
      final active = pool.acquire();
      final inputMap = {
        for (final r in regions)
          r: VoxelWorkerInput(
            VoxelMeshJob(region: r, chunks: const {}, width: 256, height: 32, depth: 256),
            {chunkFor(r): snapshot},
          ),
      };

      // Wave 1 & Wave 2 via active sessionId concurrent jobs.
      final firstThreads = <ChunkKey, int>{};
      final secondThreads = <ChunkKey, int>{};
      final batch1 = await Future.wait([
        for (final r in regions.take(4)) pool.scheduleMesh(active.sessionId, inputMap[r]!).value,
      ]);
      for (var i = 0; i < 4; i++) {
        final region = regions[i];
        firstThreads[region] = batch1[i].thread;
        expect(batch1[i].thread, pool.shardIndexForRegion(region));
      }

      final batch2 = await Future.wait([
        for (final r in regions.take(4)) pool.scheduleMesh(active.sessionId, inputMap[r]!).value,
      ]);
      for (var i = 0; i < 4; i++) {
        final region = regions[i];
        secondThreads[region] = batch2[i].thread;
        expect(secondThreads[region], firstThreads[region]);
        expect(batch2[i].stats['workerInputCacheHits'], greaterThanOrEqualTo(1));
      }

      active.dispose();
      await pool.drainReleasedSessions();
    } finally {
      pool.dispose();
    }
  });
}
