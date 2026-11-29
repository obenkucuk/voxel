import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/voxel_engine.dart';

final class _RecordingSink implements ChunkMeshSink {
  final Map<ChunkPos, ChunkMeshResult> meshes = {};

  @override
  void apply(ChunkPos pos, ChunkMeshResult result) {
    meshes[pos] = result;
  }

  @override
  void remove(ChunkPos pos) {
    meshes.remove(pos);
  }
}

final class _FlatGenerator implements ChunkGenerator {
  @override
  Uint8List generateIn(int cx, int cz, int dimension) {
    final vol = Uint8List(ChunkSize.volume);
    final blockId = dimension == 0 ? 1 : 2;
    for (var y = 0; y < 8; y++) {
      for (var z = 0; z < 16; z++) {
        for (var x = 0; x < 16; x++) {
          vol[ChunkSize.index(x, y, z)] = blockId;
        }
      }
    }
    return vol;
  }
}

ChunkGenerator _makeGen() => _FlatGenerator();

void main() {
  final table = VoxelBlockTable([
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0),
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5),
    const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.7, g: 0.3, b: 0.2),
  ]);

  test('EditDeltaCodec round-trips negative coordinates across multiple dimensions and legacy v1', () {
    const codec = EditDeltaCodec(magic: 0x56584431, version: 2, dimensions: 2, legacySingleDimensionVersion: 1);
    final original = <int, Map<ChunkPos, Map<int, int>>>{
      0: {
        (x: -5, z: -12): {ChunkSize.index(1, 10, 2): 1},
      },
      1: {
        (x: 3, z: -1): {ChunkSize.index(4, 20, 8): 2},
      },
    };
    final bytes = codec.encode(-987654321, original);
    final decoded = codec.decode(bytes);
    expect(decoded.seed, -987654321);
    expect(decoded.edits[0]![(x: -5, z: -12)]![ChunkSize.index(1, 10, 2)], 1);
    expect(decoded.edits[1]![(x: 3, z: -1)]![ChunkSize.index(4, 20, 8)], 2);

    // Encode v1 payload and decode via legacySingleDimensionVersion.
    const legacyCodec = EditDeltaCodec(magic: 0x56584431, version: 1, dimensions: 1);
    final v1Bytes = legacyCodec.encode(42, {0: original[0]!});
    final legacyDecoded = codec.decode(v1Bytes);
    expect(legacyDecoded.seed, 42);
    expect(legacyDecoded.edits[0]![(x: -5, z: -12)]![ChunkSize.index(1, 10, 2)], 1);
  });

  test('ChunkWorkerPool enforces spatial pinning + LRU column revision cache hits across edits', () async {
    final pool = ChunkWorkerPool(ChunkWorkerConfig(generator: _makeGen, table: table), workers: 2);
    await pool.start();
    try {
      final sink = _RecordingSink();
      final streamer = ChunkStreamer(table: table, sink: sink, loadRadius: 1)..jobs = pool;
      streamer.updateAround((x: 0, z: 0));

      for (var step = 0; step < 200 && !streamer.isIdle; step++) {
        streamer.update();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(streamer.isIdle, isTrue);
      expect(streamer.meshCount, 9);
      expect(sink.meshes[(x: 0, z: 0)], isNotNull);

      final hitsBefore = pool.columnCacheHits;
      // Edit an air cell inside chunk (0, 0) -> single chunk remesh, all 8 neighbours stay cached on shard!
      expect(streamer.setBlock(const IVec3(8, 20, 8), 2), isTrue);
      for (var step = 0; step < 100 && !streamer.isIdle; step++) {
        streamer.update();
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(streamer.isIdle, isTrue);
      expect(streamer.getBlockXYZ(8, 20, 8), 2);
      expect(pool.columnCacheHits - hitsBefore, greaterThanOrEqualTo(8));
    } finally {
      pool.dispose();
    }
  });
}
