import 'dart:typed_data';

import '../core/bounded_chunk_table.dart';
import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';

/// Geometry-only occupancy hierarchy for skipping empty rounded facade spans.
final class VoxelRayIndex {
  /// Creates a lazily populated occupancy ray index over [model].
  VoxelRayIndex(this.model);

  /// Backing voxel model whose chunk occupancy hierarchies are cached.
  final VoxelModel model;
  final BoundedChunkTable<_ChunkMask> _chunks = BoundedChunkTable(width: 0, height: 0, depth: 0);
  int _revision = -1;
  int _width = -1, _height = -1, _depth = -1;
  int _buildCount = 0;
  VoxelRayCursor? _reusableCursor;

  /// Number of chunks with cached hierarchical occupancy masks.
  int get cachedChunkCount => _chunks.length;

  /// Total byte size of cached occupancy masks.
  int get payloadBytes => _chunks.values.fold<int>(0, (sum, chunk) => sum + chunk.bits.lengthInBytes);

  /// Cumulative number of chunk occupancy masks built by this index.
  int get buildCount => _buildCount;

  void _syncRevision() {
    if (_revision != model.revision) {
      if (_width != model.width || _height != model.height || _depth != model.depth) {
        _width = model.width;
        _height = model.height;
        _depth = model.depth;
        _chunks.clear(width: _width, height: _height, depth: _depth);
      } else {
        _chunks.removeWhere((packed, _) {
          final key = PackedChunkKey(packed);
          return !model.hasChunkAt(key.x, key.y, key.z);
        });
      }
      _revision = model.revision;
    }
  }

  /// Mutable cursor belongs to one ray; cached masks are immutable snapshots.
  VoxelRayCursor query() {
    _syncRevision();
    return VoxelRayCursor._(this);
  }

  /// Returns a reusable cursor for sequential single-ray queries without allocating.
  VoxelRayCursor reusableQuery() {
    _syncRevision();
    final cursor = _reusableCursor;
    if (cursor == null) return _reusableCursor = VoxelRayCursor._(this);
    cursor._reset();
    return cursor;
  }

  _ChunkMask? _mask(int cx, int cy, int cz) {
    if (cx < 0 || cy < 0 || cz < 0) return null;
    final source = model.chunkAt(cx, cy, cz);
    if (source == null) return null;
    final revision = model.chunkRevisionAt(cx, cy, cz)!;
    final previous = _chunks.at(cx, cy, cz);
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
    _chunks.setAt(cx, cy, cz, result);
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
}

/// Per-ray cursor caching the active chunk mask for hierarchical empty-span
/// skipping.
final class VoxelRayCursor {
  VoxelRayCursor._(this._index);
  final VoxelRayIndex _index;
  int _chunkX = -1, _chunkY = -1, _chunkZ = -1;
  _ChunkMask? _mask;

  void _reset() {
    _chunkX = -1;
    _chunkY = -1;
    _chunkZ = -1;
    _mask = null;
  }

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
