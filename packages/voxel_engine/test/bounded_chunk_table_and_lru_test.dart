import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/streaming.dart';

void main() {
  test('BoundedChunkTable flat and sparse modes share identical semantics', () {
    for (final maxFlat in [4096, 1]) {
      final table = BoundedChunkTable<String>(width: 48, height: 32, depth: 48, maxFlatChunks: maxFlat);
      expect(table.isEmpty, isTrue);
      table.setAt(0, 0, 0, 'a');
      table.setAt(2, 1, 2, 'b');
      expect(table.length, 2);
      expect(table.at(0, 0, 0), 'a');
      expect(table.at(2, 1, 2), 'b');
      expect(table.at(1, 0, 0), isNull);
      expect(table.at(-1, 0, 0), isNull);

      expect(table.removeAt(0, 0, 0), 'a');
      expect(table.at(0, 0, 0), isNull);
      expect(table.length, 1);

      table.resize(64, 64, 64);
      expect(table.at(2, 1, 2), 'b');
      table.clear();
      expect(table.isEmpty, isTrue);
      expect(table.at(2, 1, 2), isNull);
    }
  });

  test('LruCache enforces maxEntries, maxBytes, and MRU promotion', () {
    final cache = LruCache<int, String>(maxEntries: 3, maxBytes: 10, sizeOf: (v) => v.length);
    cache.put(1, 'aaaa'); // 4B
    cache.put(2, 'bbbb'); // 8B
    expect(cache.get(1), 'aaaa'); // promote 1 -> order [2, 1]
    cache.put(3, 'cccc'); // 12B > 10B -> evicts 2 (oldest) -> [1, 3] (8B)
    expect(cache.get(2), isNull);
    expect(cache.length, 2);
    expect(cache.bytes, 8);
    // Entry exceeding maxBytes is rejected without wiping existing cache.
    cache.put(4, '01234567890');
    expect(cache.length, 2);
    expect(cache.take(1), 'aaaa');
    expect(cache.bytes, 4);
  });

  test('PackedChunkPos round-trips signed 2D chunk coords identically to ChunkStreamer.keyOf', () {
    for (final (cx, cz) in const [(0, 0), (-1, -1), (12345, -67890), (-1000000, 1000000)]) {
      final packed = PackedChunkPos.fromCoords(cx, cz);
      expect(packed.x, cx);
      expect(packed.z, cz);
      expect(packed.raw, ChunkStreamer.keyOf(cx, cz));
    }
  });

  test('BoundedChunkTable preserves exact insertion order across 30+ out-of-order chunk keys', () {
    for (final maxFlat in [4096, 1]) {
      final table = BoundedChunkTable<String>(width: 128, height: 128, depth: 128, maxFlatChunks: maxFlat);
      final expectedOrder = <int>[];
      // Insert 36 distinct keys in non-monotonic order via stride coprime to 64.
      for (var step = 0; step < 36; step++) {
        final idx = (step * 23 + 11) % 64;
        final cx = idx & 3;
        final cy = (idx >> 2) & 3;
        final cz = (idx >> 4) & 3;
        final packed = PackedChunkKey.fromCoords(cx, cy, cz).raw;
        expectedOrder.add(packed);
        table.setAt(cx, cy, cz, '$cx,$cy,$cz');
      }
      expect(table.length, 36);
      expect(table.packedKeys.toList(), expectedOrder);
    }
  });

  test('CellCoord, ChunkCoord, RegionCoord, and IVec3CoordBridge round-trip positive and negative coords', () {
    const posCell = CellCoord.xyz(33, 17, 5);
    expect(posCell.x, 33);
    expect(posCell.y, 17);
    expect(posCell.z, 5);
    expect(posCell.toChunk, const ChunkCoord.xyz(2, 1, 0));
    expect(posCell.toRegion, const RegionCoord.xyz(1, 0, 0));
    expect(posCell.localIndex, (1) | (5 << 4) | (1 << 8));
    expect(posCell.toIVec3, const IVec3(33, 17, 5));

    const negCell = CellCoord.xyz(-1, -17, -33);
    expect(negCell.toChunk, const ChunkCoord.xyz(-1, -2, -3));
    expect(negCell.toRegion, const RegionCoord.xyz(-1, -1, -2));
    expect(negCell.localIndex, 15 | (15 << 4) | (15 << 8));
    expect(negCell.toIVec3, const IVec3(-1, -17, -33));

    const chunk = ChunkCoord.xyz(3, 4, 5);
    expect(chunk.packed, PackedChunkKey.fromCoords(3, 4, 5));
    expect(chunk.toRegion, const RegionCoord.xyz(1, 2, 2));
    expect(chunk.originCell, const CellCoord.xyz(48, 64, 80));

    const negChunk = ChunkCoord.xyz(-1, -2, -3);
    expect(negChunk.toRegion, const RegionCoord.xyz(-1, -1, -2));
    expect(negChunk.originCell, const CellCoord.xyz(-16, -32, -48));

    const region = RegionCoord.xyz(2, 1, 3);
    expect(region.packed, PackedChunkKey.fromCoords(2, 1, 3));
    expect(region.originChunk, const ChunkCoord.xyz(4, 2, 6));
    expect(region.originCell, const CellCoord.xyz(64, 32, 96));

    const negRegion = RegionCoord.xyz(-1, -2, 3);
    expect(negRegion.originChunk, const ChunkCoord.xyz(-2, -4, 6));
    expect(negRegion.originCell, const CellCoord.xyz(-32, -64, 96));

    const iv = IVec3(-5, 10, -20);
    expect(iv.toCell, (x: -5, y: 10, z: -20));
    expect(iv.toCellCoord, const CellCoord.xyz(-5, 10, -20));
  });
}
