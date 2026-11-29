import 'dart:typed_data';

import '../core/voxel_model.dart';

/// Geometry-only occupancy hierarchy for skipping empty rounded facade spans.
/// Backing joints have neighboring owners and must use their own traversal.
class VoxelRayIndex {
  VoxelRayIndex(this.model);

  final VoxelModel model;
  final _chunks = <ChunkKey, _ChunkMask>{};
  // One lazily allocated page per visited 16x16 group of projection tiles.
  final _depthPages = <int, Int32List>{};
  int _revision = -1;
  (int, int, int)? _dimensions;
  int _buildCount = 0;

  int get cachedChunkCount => _chunks.length;
  int get payloadBytes =>
      _depthPages.length * 256 * 4 +
      _chunks.values.fold<int>(0, (sum, chunk) => sum + chunk.bits.lengthInBytes + (chunk.capBits?.lengthInBytes ?? 0));
  int get buildCount => _buildCount;

  /// Mutable cursor belongs to one ray; cached masks are immutable snapshots.
  VoxelRayCursor query() {
    if (_revision != model.revision) {
      _depthPages.clear();
      final dimensions = (model.width, model.height, model.depth);
      if (_dimensions != dimensions) {
        _chunks.clear();
        _dimensions = dimensions;
      } else {
        _chunks.removeWhere((key, _) => !model.hasChunk(key));
      }
      _revision = model.revision;
    }
    return VoxelRayCursor._(this);
  }

  _ChunkMask? _mask(ChunkKey key) {
    final source = model.chunkReader(key);
    if (source == null) return null;
    final revision = model.chunkRevision(key)!;
    final previous = _chunks[key];
    if (previous != null && identical(previous.source, source) && previous.revision == revision) {
      return previous;
    }
    final bits = Uint32List(147);
    if (source.isFullySolid) {
      bits.fillRange(0, bits.length, 0xffffffff);
    } else if (source.occupancy case final occ?) {
      bits.setRange(19, 147, occ.cells);
      bits[1] = occ.coarse4[0];
      bits[2] = occ.coarse4[1];
      _collapse(bits, 19, 16, 3);
      _collapse(bits, 1, 4, 0);
    } else if (model.chunkHasSortedEntries(key)) {
      // Ordered storage scans local indices directly without per-cell get() or
      // sync* generator overhead.
      source.forEachOccupied((index, _) {
        bits[19 + (index >> 5)] |= 1 << (index & 31);
      });
      _collapse(bits, 19, 16, 3);
      _collapse(bits, 3, 8, 1);
      _collapse(bits, 1, 4, 0);
    } else {
      // A sparse chunk has at most 48 entries; do not scan all 4096 cells or
      // pay the fixed hierarchy reduction cost for just a few occupied cells.
      source.forEachOccupied((index, _) {
        final local = VoxelLocalIndex(index);
        final x = local.x, y = local.y, z = local.z;
        for (var level = 0; level < 4; level++) {
          final shift = 3 - level, width = level + 1;
          final bit = (x >> shift) | ((z >> shift) << width) | ((y >> shift) << (width * 2));
          final word = const [0, 1, 3, 19][level] + (bit >> 5);
          bits[word] |= 1 << (bit & 31);
        }
      });
    }
    final result = _ChunkMask(source, revision, bits);
    _chunks[key] = result;
    _buildCount++;
    return result;
  }
}

/// OR each 2x2x2 group into one parent bit. Two adjacent Z rows fit in one
/// word at every level; combining the two Y words leaves only X to compact.
void _collapse(Uint32List bits, int source, int side, int target) {
  final rowMask = (1 << side) - 1;
  var outputBit = 0;
  for (var y = 0; y < side; y += 2) {
    for (var z = 0; z < side; z += 2) {
      final bit = y * side * side + z * side;
      final nextY = bit + side * side;
      final rows = (bits[source + (bit >> 5)] >>> (bit & 31)) | (bits[source + (nextY >> 5)] >>> (nextY & 31));
      var row = (rows | (rows >>> side)) & rowMask;
      row = (row | (row >>> 1)) & 0x5555;
      row = (row | (row >>> 1)) & 0x3333;
      row = (row | (row >>> 2)) & 0x0f0f;
      row = (row | (row >>> 4)) & 0x00ff;
      bits[target + (outputBit >> 5)] |= row << (outputBit & 31);
      outputBit += side >> 1;
    }
  }
}

class _ChunkMask {
  _ChunkMask(this.source, this.revision, this.bits);
  final VoxelChunkReader source;
  final int revision;
  final Uint32List bits;
  Uint32List? capBits;

  int firstDepth(int axis, int u0, int u1, int v0, int v1, bool forward) {
    int row(int y, int z) => (bits[19 + y * 8 + (z >> 1)] >>> ((z & 1) * 16)) & 0xffff;
    if (axis == 0) {
      var occupied = 0;
      for (var y = u0; y < u1; y++) {
        for (var z = v0; z < v1; z++) {
          occupied |= row(y, z);
        }
      }
      return occupied == 0 ? -1 : (forward ? (occupied & -occupied) : occupied).bitLength - 1;
    }
    final columns = ((1 << u1) - 1) ^ ((1 << u0) - 1);
    for (var i = 0; i < 16; i++) {
      final h = forward ? i : 15 - i;
      for (var v = v0; v < v1; v++) {
        if ((axis == 1 ? row(h, v) : row(v, h)) & columns != 0) return h;
      }
    }
    return -1;
  }

  // In an empty pitch cell, a supported cap needs a source in each of
  // the three coordinate planes through the cell. Without one of them,
  // all supports lie on a single outer face of the junction.
  Uint32List buildCapBits() {
    final caps = Uint32List(147);
    int row(int y, int z) {
      if (y < 0 || y >= 16 || z < 0 || z >= 16) return 0xffff;
      return (bits[19 + y * 8 + (z >> 1)] >>> ((z & 1) * 16)) & 0xffff;
    }

    // Unknown adjacent chunks count as occupied. A neighboring edit thus
    // never invalidates this chunk's conservative bounds.
    int acrossX(int row) => row | (row << 1) | (row >> 1) | 0x8001;
    for (var y = 0; y < 16; y++) {
      for (var z = 0; z < 16; z++) {
        final center = row(y, z);
        final sameY = center | row(y, z - 1) | row(y, z + 1);
        final sameZ = center | row(y - 1, z) | row(y + 1, z);
        final sameX = sameY | sameZ | row(y - 1, z - 1) | row(y - 1, z + 1) | row(y + 1, z - 1) | row(y + 1, z + 1);
        final potential = sameX & acrossX(sameY) & acrossX(sameZ) & ~center;
        caps[19 + y * 8 + (z >> 1)] |= potential << ((z & 1) * 16);
      }
    }
    _collapse(caps, 19, 16, 3);
    _collapse(caps, 3, 8, 1);
    _collapse(caps, 1, 4, 0);
    return caps;
  }
}

class VoxelRayCursor {
  VoxelRayCursor._(this._index);
  final VoxelRayIndex _index;
  int _chunkX = -1, _chunkY = -1, _chunkZ = -1;
  _ChunkMask? _mask;

  _ChunkMask? _chunkAt(int x, int y, int z) {
    final cx = x >> 4, cy = y >> 4, cz = z >> 4;
    if (_chunkX != cx || _chunkY != cy || _chunkZ != cz) {
      _chunkX = cx;
      _chunkY = cy;
      _chunkZ = cz;
      _mask = _index._mask((x: cx, y: cy, z: cz));
    }
    return _mask;
  }

  static const projectionSide = 6;

  /// Conservative frontmost source layer for this tile, or -1 for empty.
  /// The one-cell halo includes supports of caps crossing the tile boundary.
  int frontDepth(int axis, int u, int v, bool forward) {
    // The ray has already been clipped to the model. At its outer edge
    // rounding can put a tile just outside; use its clipped one-cell halo.
    final model = _index.model;
    final nu = axis == 0 ? model.height : model.width, nv = axis == 2 ? model.height : model.depth;
    // A fully out-of-model tile has no supporting voxel in its halo.
    if (u < -1 || v < -1 || u * projectionSide > nu || v * projectionSide > nv) {
      return -1;
    }
    final pageU = (u + 1) >> 4, pageV = (v + 1) >> 4;
    final pagesPerRow = ((nu ~/ projectionSide + 1) >> 4) + 1;
    final key = ((pageV * pagesPerRow + pageU) * 3 + axis) * 2 + (forward ? 1 : 0);
    final cache = _index._depthPages[key] ??= Int32List(256);
    final slot = ((u + 1) & 15) | (((v + 1) & 15) << 4);
    // Zero is uncomputed, one is empty, remaining values encode layer + 2.
    final cached = cache[slot];
    if (cached != 0) return cached - 2;
    final depth = axis == 0
        ? model.width
        : axis == 1
        ? model.height
        : model.depth;
    final uMin = (u * projectionSide - 1).clamp(0, nu), uEnd = ((u + 1) * projectionSide + 1).clamp(0, nu);
    final vMin = (v * projectionSide - 1).clamp(0, nv), vEnd = ((v + 1) * projectionSide + 1).clamp(0, nv);
    final chunks = (depth + 15) >> 4;
    // Bound first-use work for very deep sparse models. The first unexamined
    // layer is still a safe bound; exact picking continues at that layer.
    final inspected = chunks < 8 ? chunks : 8;
    for (var i = 0; i < inspected; i++) {
      final h = forward ? i : chunks - 1 - i;
      var best = forward ? 16 : -1;
      for (var cv = vMin >> 4; cv * 16 < vEnd; cv++) {
        for (var cu = uMin >> 4; cu * 16 < uEnd; cu++) {
          final key = switch (axis) {
            0 => (x: h, y: cu, z: cv),
            1 => (x: cu, y: h, z: cv),
            _ => (x: cu, y: cv, z: h),
          };
          final mask = _index._mask(key);
          if (mask == null) continue;
          final d = mask.firstDepth(
            axis,
            (uMin - cu * 16).clamp(0, 16),
            (uEnd - cu * 16).clamp(0, 16),
            (vMin - cv * 16).clamp(0, 16),
            (vEnd - cv * 16).clamp(0, 16),
            forward,
          );
          if (d >= 0 && (forward ? d < best : d > best)) best = d;
        }
      }
      if (best >= 0 && best < 16) {
        final layer = h * 16 + best;
        cache[slot] = layer + 2;
        return layer;
      }
    }
    final layer = inspected == chunks
        ? -1
        : forward
        ? inspected * 16
        : (chunks - inspected) * 16 - 1;
    cache[slot] = layer + 2;
    return layer;
  }

  /// Can an aligned empty region returned by [emptySpan] contain a cap?
  bool mayContainCap(int x, int y, int z, int size) {
    final mask = _chunkAt(x, y, z);
    if (mask == null) return true;
    final bits = mask.capBits ??= mask.buildCapBits();
    final shift = size.bitLength - 1, level = 3 - shift, width = level + 1;
    final bit = ((x & 15) >> shift) | (((z & 15) >> shift) << width) | (((y & 15) >> shift) << (2 * width));
    return bits[const [0, 1, 3, 19][level] + (bit >> 5)] & (1 << (bit & 31)) != 0;
  }

  /// Read all eight junction support bits from the current source chunk.
  /// Non-joint axes repeat a source at both corners. A crossing into another
  /// chunk is handled by the caller's general occupancy query.
  int? localSupportMask(int qx, int qy, int qz) {
    final x = (qx >> 1) & 15, y = (qy >> 1) & 15, z = (qz >> 1) & 15;
    final gx = qx & 1, gy = qy & 1, gz = qz & 1;
    if (x + gx == 16 || y + gy == 16 || z + gz == 16) return null;
    final bits = _chunkAt(qx >> 1, qy >> 1, qz >> 1)?.bits;
    if (bits == null) return 0;
    int pair(int y, int z) {
      final two = bits[19 + y * 8 + (z >> 1)] >>> (x + ((z & 1) << 4));
      return gx == 0 ? (two & 1) * 3 : two & 3;
    }

    final a = pair(y, z);
    final b = gy == 0 ? a : pair(y + 1, z);
    final ab = a | (b << 2);
    if (gz == 0) return ab * 17;
    final c = pair(y, z + 1);
    final d = gy == 0 ? c : pair(y + 1, z + 1);
    return ab | (c << 4) | (d << 6);
  }

  /// Aligned empty cube size (16, 8, 4, 2, 1), or zero for an occupied cell.
  int emptySpan(int x, int y, int z) {
    final mask = _chunkAt(x, y, z);
    if (mask == null) return 16;
    x &= 15;
    y &= 15;
    z &= 15;
    final bits = mask.bits;
    final octant = (x >> 3) | ((z >> 3) << 1) | ((y >> 3) << 2);
    if (bits[0] & (1 << octant) == 0) return 8;
    final quarter = (x >> 2) | ((z >> 2) << 2) | ((y >> 2) << 4);
    if (bits[1 + (quarter >> 5)] & (1 << (quarter & 31)) == 0) return 4;
    final pair = (x >> 1) | ((z >> 1) << 3) | ((y >> 1) << 6);
    if (bits[3 + (pair >> 5)] & (1 << (pair & 31)) == 0) return 2;
    final cell = x | (z << 4) | (y << 8);
    if (bits[19 + (cell >> 5)] & (1 << (cell & 31)) == 0) return 1;
    return 0;
  }
}
