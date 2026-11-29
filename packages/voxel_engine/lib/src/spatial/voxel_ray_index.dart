import 'dart:collection';
import 'dart:typed_data';

import '../core/voxel_model.dart';

/// Geometry-only occupancy hierarchy for skipping empty rounded facade spans.
final class VoxelRayIndex {
  VoxelRayIndex(this.model);

  static const _maxFlatChunks = 4096;

  final VoxelModel model;
  final HashMap<int, _ChunkMask> _chunks = HashMap();
  int _chunksX = 0, _chunksY = 0, _chunksZ = 0;
  List<_ChunkMask?>? _flatChunks;
  // One lazily allocated page per visited 16x16 group of projection tiles.
  final HashMap<int, Int32List> _depthPages = HashMap();
  int _revision = -1;
  int _width = -1, _height = -1, _depth = -1;
  int _buildCount = 0;

  int get cachedChunkCount => _chunks.length;
  int get payloadBytes =>
      _depthPages.length * 256 * 4 + _chunks.values.fold<int>(0, (sum, chunk) => sum + chunk.bits.lengthInBytes);
  int get buildCount => _buildCount;

  void _initFlatChunks() {
    _chunksX = (_width + 15) >> 4;
    _chunksY = (_height + 15) >> 4;
    _chunksZ = (_depth + 15) >> 4;
    final total = _chunksX * _chunksY * _chunksZ;
    _flatChunks = total > 0 && total <= _maxFlatChunks ? List<_ChunkMask?>.filled(total, null) : null;
  }

  void _setFlatChunk(int cx, int cy, int cz, _ChunkMask? mask) {
    final flat = _flatChunks;
    if (flat != null && cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
      flat[(cy * _chunksZ + cz) * _chunksX + cx] = mask;
    }
  }

  /// Mutable cursor belongs to one ray; cached masks are immutable snapshots.
  VoxelRayCursor query() {
    if (_revision != model.revision) {
      _depthPages.clear();
      if (_width != model.width || _height != model.height || _depth != model.depth) {
        _chunks.clear();
        _width = model.width;
        _height = model.height;
        _depth = model.depth;
        _initFlatChunks();
      } else {
        _chunks.removeWhere((packed, _) {
          final key = PackedChunkKey(packed);
          if (model.hasChunkAt(key.x, key.y, key.z)) return false;
          _setFlatChunk(key.x, key.y, key.z, null);
          return true;
        });
      }
      _revision = model.revision;
    }
    return VoxelRayCursor._(this);
  }

  _ChunkMask? _mask(int cx, int cy, int cz) {
    if (cx < 0 || cy < 0 || cz < 0) return null;
    final source = model.chunkAt(cx, cy, cz);
    if (source == null) return null;
    final revision = model.chunkRevisionAt(cx, cy, cz)!;
    final flat = _flatChunks;
    final _ChunkMask? previous;
    int packed = -1;
    if (flat != null && cx < _chunksX && cy < _chunksY && cz < _chunksZ) {
      previous = flat[(cy * _chunksZ + cz) * _chunksX + cx];
    } else {
      packed = PackedChunkKey.fromCoords(cx, cy, cz).raw;
      previous = _chunks[packed];
    }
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
    } else if (model.chunkHasSortedEntriesAt(cx, cy, cz)) {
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
    if (packed < 0) packed = PackedChunkKey.fromCoords(cx, cy, cz).raw;
    _chunks[packed] = result;
    _setFlatChunk(cx, cy, cz, result);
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

final class _ChunkMask {
  _ChunkMask(this.source, this.revision, this.bits);
  final VoxelChunkReader source;
  final int revision;
  final Uint32List bits;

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
}

final class VoxelRayCursor {
  VoxelRayCursor._(this._index);
  final VoxelRayIndex _index;
  int _chunkX = -1, _chunkY = -1, _chunkZ = -1;
  _ChunkMask? _mask;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  _ChunkMask? _chunkAt(int x, int y, int z) {
    final cx = x >> 4, cy = y >> 4, cz = z >> 4;
    if (_chunkX != cx || _chunkY != cy || _chunkZ != cz) {
      _chunkX = cx;
      _chunkY = cy;
      _chunkZ = cz;
      _mask = _index._mask(cx, cy, cz);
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
          final mask = switch (axis) {
            0 => _index._mask(h, cu, cv),
            1 => _index._mask(cu, h, cv),
            _ => _index._mask(cu, cv, h),
          };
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
