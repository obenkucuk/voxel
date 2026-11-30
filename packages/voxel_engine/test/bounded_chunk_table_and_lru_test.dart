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
}
