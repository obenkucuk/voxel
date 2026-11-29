import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';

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
}
