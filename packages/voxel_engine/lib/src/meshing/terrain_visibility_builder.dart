import 'dart:typed_data';

import 'terrain_mesher_scratch.dart';

/// 15-bit face-connectivity mask for a `16³` terrain section (Tommaso Checchi cave culling).
extension type const SectionVisibilityMask(int raw) {
  /// Mask where all 6 section faces are mutually visible.
  static const SectionVisibilityMask all = SectionVisibilityMask(0x7FFF);

  /// Mask where no two distinct section faces can see each other.
  static const SectionVisibilityMask none = SectionVisibilityMask(0);

  /// Whether face [from] (`0..5`: `-Y, +Y, -X, +X, -Z, +Z`) can see face [to].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool connects(int from, int to) {
    if (from == to) return true;
    final bit = TerrainVisibilityBuilder.pairBit[from * 6 + to];
    return bit >= 0 && (raw & (1 << bit)) != 0;
  }
}

/// Computes 15-bit per-section cave visibility masks (`Uint16List(8)`) for a
/// `16×128×16` terrain chunk using flood-fill over non-opaque cells.
///
/// Uses a `512`-byte `Uint32List(128)` bitset (8× smaller than a byte table)
/// and exits each section early as soon as all 6 faces are mutually connected.
final class TerrainVisibilityBuilder {
  /// Creates a stateless terrain section visibility builder.
  const TerrainVisibilityBuilder();

  /// Lookup table mapping an ordered face pair `from * 6 + to` to its bit
  /// index (`0..14`) in a [SectionVisibilityMask], or `-1` on the diagonal.
  static const List<int> pairBit = [
    -1, 0, 1, 2, 3, 4, // from 0 (-Y)
    0, -1, 5, 6, 7, 8, // from 1 (+Y)
    1, 5, -1, 9, 10, 11, // from 2 (-X)
    2, 6, 9, -1, 12, 13, // from 3 (+X)
    3, 7, 10, 12, -1, 14, // from 4 (-Z)
    4, 8, 11, 13, 14, -1, // from 5 (+Z)
  ];

  /// Computes the 8 per-section visibility masks for the center chunk in
  /// [scratch] and populates `scratch.sectionFlags`.
  Uint16List compute(TerrainMesherScratch scratch, Uint8List opaque, {required int topY, Uint8List? skippableOpaque}) {
    final result = Uint16List(8);
    final visited = scratch.visVisited;
    final queue = scratch.visQueue;
    final blocks = scratch.blocks;
    final sectionFlags = scratch.sectionFlags;
    final skipOpaque = skippableOpaque ?? opaque;

    for (var sy = 0; sy < 8; sy++) {
      final yBase = sy * 16;
      if (yBase > topY) {
        result[sy] = SectionVisibilityMask.all.raw;
        sectionFlags[sy] = terrainSectionEmpty;
        continue;
      }

      var opaqueCount = 0;
      var skippableCount = 0;
      var nonAirCount = 0;
      for (var ly = 0; ly < 16; ly++) {
        final y = yBase + ly;
        for (var lz = 0; lz < 16; lz++) {
          final row = terrainCellIndex(0, y, lz);
          for (var lx = 0; lx < 16; lx++) {
            final id = blocks[row + lx];
            if (id != 0) {
              nonAirCount++;
              if (opaque[id] != 0) {
                opaqueCount++;
                if (skipOpaque[id] != 0) skippableCount++;
              }
            }
          }
        }
      }
      sectionFlags[sy] = nonAirCount == 0
          ? terrainSectionEmpty
          : (skippableCount == 4096 ? terrainSectionAllSkippableOpaque : 0);
      if (opaqueCount == 4096) {
        result[sy] = SectionVisibilityMask.none.raw;
        continue;
      }
      if (opaqueCount == 0) {
        result[sy] = SectionVisibilityMask.all.raw;
        continue;
      }

      visited.fillRange(0, 128, 0);
      var visMask = 0;

      for (var idx = 0; idx < 4096; idx++) {
        final word = idx >> 5;
        final bit = 1 << (idx & 31);
        if ((visited[word] & bit) != 0) continue;
        final sx = idx & 15;
        final sz = (idx >> 4) & 15;
        final sLocalY = idx >> 8;
        if (opaque[blocks[terrainCellIndex(sx, yBase + sLocalY, sz)]] != 0) continue;

        visited[word] |= bit;
        var head = 0;
        var tail = 0;
        queue[tail++] = idx;
        var touches = 0;

        while (head < tail) {
          final cur = queue[head++];
          final cx = cur & 15;
          final cz = (cur >> 4) & 15;
          final cy = cur >> 8;

          if (cy == 0) touches |= 1 << 0;
          if (cy == 15) touches |= 1 << 1;
          if (cx == 0) touches |= 1 << 2;
          if (cx == 15) touches |= 1 << 3;
          if (cz == 0) touches |= 1 << 4;
          if (cz == 15) touches |= 1 << 5;

          if (cx > 0) {
            final next = cur - 1;
            final nw = next >> 5;
            final nb = 1 << (next & 31);
            if ((visited[nw] & nb) == 0 && opaque[blocks[terrainCellIndex(cx - 1, yBase + cy, cz)]] == 0) {
              visited[nw] |= nb;
              queue[tail++] = next;
            }
          }
          if (cx < 15) {
            final next = cur + 1;
            final nw = next >> 5;
            final nb = 1 << (next & 31);
            if ((visited[nw] & nb) == 0 && opaque[blocks[terrainCellIndex(cx + 1, yBase + cy, cz)]] == 0) {
              visited[nw] |= nb;
              queue[tail++] = next;
            }
          }
          if (cz > 0) {
            final next = cur - 16;
            final nw = next >> 5;
            final nb = 1 << (next & 31);
            if ((visited[nw] & nb) == 0 && opaque[blocks[terrainCellIndex(cx, yBase + cy, cz - 1)]] == 0) {
              visited[nw] |= nb;
              queue[tail++] = next;
            }
          }
          if (cz < 15) {
            final next = cur + 16;
            final nw = next >> 5;
            final nb = 1 << (next & 31);
            if ((visited[nw] & nb) == 0 && opaque[blocks[terrainCellIndex(cx, yBase + cy, cz + 1)]] == 0) {
              visited[nw] |= nb;
              queue[tail++] = next;
            }
          }
          if (cy > 0) {
            final next = cur - 256;
            final nw = next >> 5;
            final nb = 1 << (next & 31);
            if ((visited[nw] & nb) == 0 && opaque[blocks[terrainCellIndex(cx, yBase + cy - 1, cz)]] == 0) {
              visited[nw] |= nb;
              queue[tail++] = next;
            }
          }
          if (cy < 15) {
            final next = cur + 256;
            final nw = next >> 5;
            final nb = 1 << (next & 31);
            if ((visited[nw] & nb) == 0 && opaque[blocks[terrainCellIndex(cx, yBase + cy + 1, cz)]] == 0) {
              visited[nw] |= nb;
              queue[tail++] = next;
            }
          }
        }

        if (touches == 0x3F) {
          visMask = SectionVisibilityMask.all.raw;
          break;
        }
        if (touches != 0) {
          for (var a = 0; a < 6; a++) {
            if ((touches & (1 << a)) == 0) continue;
            for (var b = a + 1; b < 6; b++) {
              if ((touches & (1 << b)) == 0) continue;
              visMask |= 1 << pairBit[a * 6 + b];
            }
          }
          if (visMask == SectionVisibilityMask.all.raw) break;
        }
      }
      result[sy] = visMask;
    }
    return result;
  }
}
