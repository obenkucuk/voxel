import 'voxel_coords.dart';

/// Shared bounded 3D chunk table combining O(1) flat array indexing (when total
/// chunk slots <= [maxFlatChunks]) with a packed-int sparse insertion-ordered map fallback.
///
/// Used across `VoxelModel`, `VoxelRayIndex`, `VoxelMaskGrid`, and worker scan
/// mirrors so every bounded chunked volume shares one zero-allocation lookup
/// and key-packing substrate.
final class BoundedChunkTable<T extends Object> {
  /// Creates a chunk table sized for a volume of [width] × [height] × [depth] cells.
  BoundedChunkTable({required int width, required int height, required int depth, this.maxFlatChunks = 4096}) {
    _initFlat(width, height, depth);
  }

  /// Maximum number of chunk slots before falling back exclusively to sparse storage.
  final int maxFlatChunks;
  final Map<int, T> _sparse = <int, T>{};
  int _chunksX = 0, _chunksY = 0, _chunksZ = 0;
  List<T?>? _flat;
  int _lastKey = -1;
  T? _lastValue;

  /// Number of chunk slots along the X axis.
  int get chunksX => _chunksX;

  /// Number of chunk slots along the Y axis.
  int get chunksY => _chunksY;

  /// Number of chunk slots along the Z axis.
  int get chunksZ => _chunksZ;

  /// Direct flat chunk array when total chunk slots <= [maxFlatChunks], or `null`
  /// when using sparse-only storage.
  List<T?>? get flatChunks => _flat;

  /// Number of populated chunks currently stored in the table.
  int get length => _sparse.length;

  /// Whether the table contains no chunks.
  bool get isEmpty => _sparse.isEmpty;

  /// Whether the table contains at least one chunk.
  bool get isNotEmpty => _sparse.isNotEmpty;

  /// Packed integer keys of all populated chunks.
  Iterable<int> get packedKeys => _sparse.keys;

  /// Values of all populated chunks.
  Iterable<T> get values => _sparse.values;

  /// Packed key-value entries of all populated chunks.
  Iterable<MapEntry<int, T>> get entries => _sparse.entries;

  void _initFlat(int width, int height, int depth) {
    _chunksX = width > 0 ? (width + 15) >> 4 : 0;
    _chunksY = height > 0 ? (height + 15) >> 4 : 0;
    _chunksZ = depth > 0 ? (depth + 15) >> 4 : 0;
    final total = _chunksX * _chunksY * _chunksZ;
    _flat = total > 0 && total <= maxFlatChunks ? List<T?>.filled(total, null) : null;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void _invalidateLast() {
    _lastKey = -1;
    _lastValue = null;
  }

  /// Whether a chunk exists for the [packed] chunk key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool containsPacked(int packed) => _sparse.containsKey(packed);

  /// Returns the chunk stored under the [packed] key, or `null` if absent.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  T? byPacked(int packed) {
    if (packed == _lastKey) return _lastValue;
    final value = _sparse[packed];
    _lastKey = packed;
    _lastValue = value;
    return value;
  }

  /// Returns the chunk at chunk coordinates `([cx], [cy], [cz])`, or `null` if absent.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  T? at(int cx, int cy, int cz) {
    final flat = _flat;
    if (flat != null) {
      if (cx < 0 || cx >= _chunksX || cy < 0 || cy >= _chunksY || cz < 0 || cz >= _chunksZ) {
        return null;
      }
      return flat[(cy * _chunksZ + cz) * _chunksX + cx];
    }
    return cx < 0 || cy < 0 || cz < 0 ? null : byPacked(PackedChunkKey.fromCoords(cx, cy, cz).raw);
  }

  /// Stores [value] at chunk coordinates `([cx], [cy], [cz])`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void setAt(int cx, int cy, int cz, T value) {
    final packed = PackedChunkKey.fromCoords(cx, cy, cz).raw;
    _sparse[packed] = value;
    final flat = _flat;
    if (flat != null && cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
      flat[(cy * _chunksZ + cz) * _chunksX + cx] = value;
    }
    _lastKey = packed;
    _lastValue = value;
  }

  /// Removes and returns the chunk at `([cx], [cy], [cz])`, or `null` if absent.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  T? removeAt(int cx, int cy, int cz) {
    if (cx < 0 || cy < 0 || cz < 0) return null;
    final packed = PackedChunkKey.fromCoords(cx, cy, cz).raw;
    final removed = _sparse.remove(packed);
    final flat = _flat;
    if (flat != null && cx < _chunksX && cy < _chunksY && cz < _chunksZ) {
      flat[(cy * _chunksZ + cz) * _chunksX + cx] = null;
    }
    if (_lastKey == packed) _invalidateLast();
    return removed;
  }

  /// Removes the chunk stored under the [packed] key, if present.
  void removePacked(int packed) {
    if (_sparse.remove(packed) == null) return;
    final flat = _flat;
    if (flat != null) {
      final key = PackedChunkKey(packed);
      final cx = key.x, cy = key.y, cz = key.z;
      if (cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
        flat[(cy * _chunksZ + cz) * _chunksX + cx] = null;
      }
    }
    if (_lastKey == packed) _invalidateLast();
  }

  /// Removes all entries satisfying [test] from both sparse and flat storage.
  void removeWhere(bool Function(int packed, T value) test) {
    final flat = _flat;
    _sparse.removeWhere((packed, value) {
      if (!test(packed, value)) return false;
      if (flat != null) {
        final key = PackedChunkKey(packed);
        final cx = key.x, cy = key.y, cz = key.z;
        if (cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
          flat[(cy * _chunksZ + cz) * _chunksX + cx] = null;
        }
      }
      if (_lastKey == packed) _invalidateLast();
      return true;
    });
  }

  /// Rebuilds the flat index for new volume dimensions `[width] × [height] × [depth]`.
  void resize(int width, int height, int depth) {
    _initFlat(width, height, depth);
    _invalidateLast();
    final flat = _flat;
    if (flat == null) return;
    for (final entry in _sparse.entries) {
      final key = PackedChunkKey(entry.key);
      final cx = key.x, cy = key.y, cz = key.z;
      if (cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
        flat[(cy * _chunksZ + cz) * _chunksX + cx] = entry.value;
      }
    }
  }

  /// Removes all chunks and optionally resizes the backing flat array.
  void clear({int? width, int? height, int? depth}) {
    _sparse.clear();
    _invalidateLast();
    if (width != null && height != null && depth != null) {
      _initFlat(width, height, depth);
    } else {
      _flat?.fillRange(0, _flat!.length, null);
    }
  }

  /// Replaces all stored chunks with [entries] and resizes for the given dimensions.
  void replaceAll(Iterable<MapEntry<int, T>> entries, {required int width, required int height, required int depth}) {
    _sparse
      ..clear()
      ..addEntries(entries);
    resize(width, height, depth);
  }
}
