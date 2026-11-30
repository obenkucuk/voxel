import 'dart:collection';
import 'dart:typed_data';

import 'voxel_block_table.dart';
import 'voxel_chunk.dart';
import 'voxel_model.dart';

/// Signed 51-bit packed chunk key (`17` bits/axis with bias `65536`, safe on
/// both 64-bit native VMs and 53-bit JS numbers; valid chunk range `-65536..65535`).
extension type const SignedPackedChunkKey(int raw) {
  /// Minimum signed chunk coordinate representable per axis (`-65536`).
  static const int minCoord = -65536;

  /// Maximum signed chunk coordinate representable per axis (`65535`).
  static const int maxCoord = 65535;
  static const int _bias = 65536;
  static const int _stride = 131072; // 1 << 17
  static const int _strideSq = _stride * _stride;

  /// Packs signed chunk coordinates `([cx], [cy], [cz])` into a 51-bit key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory SignedPackedChunkKey.fromCoords(int cx, int cy, int cz) {
    assert(
      cx >= minCoord && cx <= maxCoord && cy >= minCoord && cy <= maxCoord && cz >= minCoord && cz <= maxCoord,
      'Chunk coordinate ($cx, $cy, $cz) exceeds signed 17-bit range [$minCoord, $maxCoord].',
    );
    return SignedPackedChunkKey((cx + _bias) + ((cy + _bias) + (cz + _bias) * _stride) * _stride);
  }

  /// Packs a signed [ChunkKey] record into a 51-bit key.
  factory SignedPackedChunkKey.fromKey(ChunkKey key) => SignedPackedChunkKey.fromCoords(key.x, key.y, key.z);

  /// Unpacked signed chunk X coordinate.
  int get x => (raw % _stride) - _bias;

  /// Unpacked signed chunk Y coordinate.
  int get y => ((raw ~/ _stride) % _stride) - _bias;

  /// Unpacked signed chunk Z coordinate.
  int get z => (raw ~/ _strideSq) - _bias;

  /// Unpacks this key into a [ChunkKey] record.
  ChunkKey get toChunkKey => (x: x, y: y, z: z);
}

/// Chunked infinite/streaming voxel volume implementing [VoxelGridReader].
///
/// Supports negative world coordinates (`-1048576..1048575` cells per axis via
/// signed 51-bit keys and arithmetic right shifts) and maintains an O(1) toroidal
/// ring window around active chunks alongside an overflow table so scattered
/// coordinates never clobber live chunks.
final class VoxelWorldGrid implements VoxelGridReader {
  /// Creates a streaming world grid with a toroidal ring of [ringSize] × [ringSize] × [sectionsY] chunks.
  VoxelWorldGrid({int ringSize = 32, int sectionsY = 8, this.minChunkY = 0})
    : assert(ringSize > 0 && (ringSize & (ringSize - 1)) == 0, 'ringSize must be a power of two.'),
      assert(sectionsY > 0),
      _ringSize = ringSize,
      _ringMask = ringSize - 1,
      _sectionsY = sectionsY,
      _ring = List<VoxelChunk?>.filled(ringSize * ringSize * sectionsY, null),
      _ringKeys = List<int>.filled(ringSize * ringSize * sectionsY, _emptySlot);

  static const int _emptySlot = -1;

  final int _ringSize;
  final int _ringMask;
  final int _sectionsY;

  /// Lowest chunk Y index stored directly in the toroidal ring window.
  final int minChunkY;
  final List<VoxelChunk?> _ring;
  final List<int> _ringKeys;
  final HashMap<int, VoxelChunk> _overflow = HashMap();
  final HashMap<int, ChunkKey> _activeKeys = HashMap();

  int _loadedChunkCount = 0;
  int _minCx = 0;
  int _minCy = 0;
  int _minCz = 0;
  int _maxCx = -1;
  int _maxCy = -1;
  int _maxCz = -1;

  /// Horizontal width and depth of the toroidal ring window in chunks.
  int get ringSize => _ringSize;

  /// Vertical height of the toroidal ring window in chunks.
  int get sectionsY => _sectionsY;

  /// Number of currently loaded non-empty chunks across the ring and overflow table.
  int get loadedChunkCount => _loadedChunkCount;

  /// Coordinates of all currently loaded chunks.
  Iterable<ChunkKey> get chunkKeys => _activeKeys.values;

  @override
  int get minX => _loadedChunkCount == 0 ? 0 : _minCx * voxelChunkSize;

  @override
  int get minY => _loadedChunkCount == 0 ? 0 : _minCy * voxelChunkSize;

  @override
  int get minZ => _loadedChunkCount == 0 ? 0 : _minCz * voxelChunkSize;

  @override
  int get maxX => _loadedChunkCount == 0 ? 0 : (_maxCx + 1) * voxelChunkSize;

  @override
  int get maxY => _loadedChunkCount == 0 ? 0 : (_maxCy + 1) * voxelChunkSize;

  @override
  int get maxZ => _loadedChunkCount == 0 ? 0 : (_maxCz + 1) * voxelChunkSize;

  @override
  int get width => maxX - minX;

  @override
  int get height => maxY - minY;

  @override
  int get depth => maxZ - minZ;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int _slot(int cx, int sy, int cz) => ((cz & _ringMask) * _ringSize + (cx & _ringMask)) * _sectionsY + sy;

  @override
  VoxelChunkReader? chunkReader(ChunkKey key) => chunkAt(key.x, key.y, key.z);

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelChunkReader? chunkAt(int cx, int cy, int cz) => _chunkAt(cx, cy, cz);

  /// Whether a chunk is loaded at chunk coordinates `([cx], [cy], [cz])`.
  bool hasChunk(int cx, int cy, int cz) => _chunkAt(cx, cy, cz) != null;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelChunk? _chunkAt(int cx, int cy, int cz) {
    final packed = SignedPackedChunkKey.fromCoords(cx, cy, cz).raw;
    final sy = cy - minChunkY;
    if (sy >= 0 && sy < _sectionsY) {
      final slot = _slot(cx, sy, cz);
      if (_ringKeys[slot] == packed) return _ring[slot];
    }
    return _overflow.isEmpty ? null : _overflow[packed];
  }

  /// Reads the cell value at signed world cell `([x], [y], [z])`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int cellAt(int x, int y, int z) {
    final chunk = _chunkAt(x >> 4, y >> 4, z >> 4);
    if (chunk == null) return 0;
    return chunk.get(VoxelLocalIndex.fromCoords(x, y, z).raw);
  }

  /// Writes [value] at signed world cell `([x], [y], [z])`.
  ///
  /// Returns `true` when the cell changed.
  bool setCell(int x, int y, int z, int value) {
    final cx = x >> 4;
    final cy = y >> 4;
    final cz = z >> 4;
    final local = VoxelLocalIndex.fromCoords(x, y, z).raw;
    var chunk = _chunkAt(cx, cy, cz);
    if (chunk == null) {
      if (value == 0) return false;
      chunk = VoxelChunk()..set(local, value);
      _insertChunk(cx, cy, cz, chunk);
      return true;
    }
    if (!chunk.set(local, value)) return false;
    if (chunk.count == 0) {
      _removeChunk(cx, cy, cz);
    }
    return true;
  }

  /// Replaces a full `(cx, cz)` vertical column from raw byte [blockIds] laid out
  /// as `[sectionsY]` consecutive `4096`-byte slices (`x | (z << 4) | (yLocal << 8)`).
  void putColumn(int cx, int cz, Uint8List blockIds, {int? sectionsY, int? baseChunkY}) {
    final count = sectionsY ?? _sectionsY;
    final baseY = baseChunkY ?? minChunkY;
    final expectedBytes = count * voxelChunkVolume;
    if (blockIds.length < expectedBytes) {
      throw RangeError('Expected at least $expectedBytes bytes for column ($cx, $cz), got ${blockIds.length}.');
    }
    for (var sy = 0; sy < count; sy++) {
      final cy = baseY + sy;
      final chunk = VoxelChunk.fromBlockIds(blockIds, offset: sy * voxelChunkVolume);
      if (chunk.count == 0) {
        _removeChunk(cx, cy, cz);
      } else {
        _insertChunk(cx, cy, cz, chunk);
      }
    }
  }

  /// Removes all chunks in vertical column `([cx], [cz])`.
  void dropColumn(int cx, int cz, {int? sectionsY, int? baseChunkY}) {
    final count = sectionsY ?? _sectionsY;
    final baseY = baseChunkY ?? minChunkY;
    for (var sy = 0; sy < count; sy++) {
      _removeChunk(cx, baseY + sy, cz);
    }
  }

  /// Clears all loaded chunks.
  void clear() {
    _ring.fillRange(0, _ring.length, null);
    _ringKeys.fillRange(0, _ringKeys.length, _emptySlot);
    _overflow.clear();
    _activeKeys.clear();
    _loadedChunkCount = 0;
    _minCx = _minCy = _minCz = 0;
    _maxCx = _maxCy = _maxCz = -1;
  }

  void _insertChunk(int cx, int cy, int cz, VoxelChunk chunk) {
    final packed = SignedPackedChunkKey.fromCoords(cx, cy, cz).raw;
    final sy = cy - minChunkY;
    final isNew = !_activeKeys.containsKey(packed);
    _activeKeys[packed] = (x: cx, y: cy, z: cz);

    if (sy >= 0 && sy < _sectionsY) {
      final slot = _slot(cx, sy, cz);
      final existingKey = _ringKeys[slot];
      if (existingKey != _emptySlot && existingKey != packed) {
        final displaced = _ring[slot];
        if (displaced != null) {
          _overflow[existingKey] = displaced;
        }
      }
      _overflow.remove(packed);
      _ringKeys[slot] = packed;
      _ring[slot] = chunk;
    } else {
      _overflow[packed] = chunk;
    }

    if (isNew) {
      _loadedChunkCount++;
      if (_loadedChunkCount == 1) {
        _minCx = _maxCx = cx;
        _minCy = _maxCy = cy;
        _minCz = _maxCz = cz;
      } else {
        if (cx < _minCx) _minCx = cx;
        if (cx > _maxCx) _maxCx = cx;
        if (cy < _minCy) _minCy = cy;
        if (cy > _maxCy) _maxCy = cy;
        if (cz < _minCz) _minCz = cz;
        if (cz > _maxCz) _maxCz = cz;
      }
    }
  }

  void _removeChunk(int cx, int cy, int cz) {
    final packed = SignedPackedChunkKey.fromCoords(cx, cy, cz).raw;
    if (_activeKeys.remove(packed) == null) return;

    final sy = cy - minChunkY;
    if (sy >= 0 && sy < _sectionsY) {
      final slot = _slot(cx, sy, cz);
      if (_ringKeys[slot] == packed) {
        _ringKeys[slot] = _emptySlot;
        _ring[slot] = null;
      }
    }
    _overflow.remove(packed);
    _loadedChunkCount--;

    if (_loadedChunkCount == 0) {
      _minCx = _minCy = _minCz = 0;
      _maxCx = _maxCy = _maxCz = -1;
      return;
    }
    if (cx == _minCx || cx == _maxCx || cy == _minCy || cy == _maxCy || cz == _minCz || cz == _maxCz) {
      _recomputeBounds();
    }
  }

  void _recomputeBounds() {
    var first = true;
    for (final key in _activeKeys.values) {
      if (first) {
        _minCx = _maxCx = key.x;
        _minCy = _maxCy = key.y;
        _minCz = _maxCz = key.z;
        first = false;
      } else {
        if (key.x < _minCx) _minCx = key.x;
        if (key.x > _maxCx) _maxCx = key.x;
        if (key.y < _minCy) _minCy = key.y;
        if (key.y > _maxCy) _maxCy = key.y;
        if (key.z < _minCz) _minCz = key.z;
        if (key.z > _maxCz) _maxCz = key.z;
      }
    }
  }
}

/// [VoxelQuery] view over a [VoxelWorldGrid] paired with a [VoxelBlockTable].
final class VoxelWorldQuery implements VoxelQuery {
  /// Creates a [VoxelQuery] view pairing [grid] with [table].
  const VoxelWorldQuery(this.grid, this.table);

  /// Underlying streaming world grid queried for cell IDs.
  final VoxelWorldGrid grid;

  @override
  final VoxelBlockTable table;

  @override
  int getBlockXYZ(int x, int y, int z) => grid.cellAt(x, y, z);
}
