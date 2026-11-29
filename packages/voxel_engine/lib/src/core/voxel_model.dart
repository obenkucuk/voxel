import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart';

import 'ivec3.dart';
import 'voxel_box_model.dart';
import 'voxel_chunk.dart';
export 'voxel_chunk.dart';

typedef VoxelCell = ({int x, int y, int z});
typedef ChunkKey = ({int x, int y, int z});

/// Zero-cost 51-bit packed chunk coordinate key (17 bits/axis, safe on both
/// native 64-bit ints and JavaScript 53-bit numbers; up to 2M cells per axis).
/// Supports non-negative chunk/region coordinates in `[0, 131071]`.
extension type const PackedChunkKey(int raw) {
  static const _stride = 131072; // 1 << 17
  static const _strideSq = _stride * _stride;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkKey.fromCoords(int cx, int cy, int cz) => PackedChunkKey(cx + (cy + cz * _stride) * _stride);

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkKey.fromKey(ChunkKey key) => PackedChunkKey.fromCoords(key.x, key.y, key.z);

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get x => raw % _stride;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get y => (raw ~/ _stride) % _stride;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get z => raw ~/ _strideSq;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  ChunkKey get toChunkKey => (x: x, y: y, z: z);
}

class VoxelChange {
  const VoxelChange({this.chunks = const {}, this.cells, this.resized = false, this.reset = false});
  final Set<ChunkKey> chunks;

  /// Complete changed-cell list when known; null requires chunk-wide updates.
  /// Every cell must belong to [chunks]. Producers cap this at [maxTrackedCells]
  /// and use null for larger transactions rather than retaining a bulk edit.
  final List<VoxelCell>? cells;
  static const maxTrackedCells = 64;
  final bool resized;
  final bool reset;
  bool get isEmpty => chunks.isEmpty && !resized && !reset;
}

/// Read-only chunked voxel grid contract shared by [VoxelModel],
/// [VoxelWorldGrid], and worker snapshot mirrors during raycasting.
abstract interface class VoxelGridReader {
  int get minX;
  int get minY;
  int get minZ;
  int get maxX;
  int get maxY;
  int get maxZ;
  int get width;
  int get height;
  int get depth;
  VoxelChunkReader? chunkReader(ChunkKey key);
  VoxelChunkReader? chunkAt(int cx, int cy, int cz);
}

/// Pure Dart model; no scene, GPU, widget, or physics objects. Axis Y is up.
/// Expected O(1) cell lookup/write; storage follows occupied chunks.
class VoxelModel implements VoxelGridReader {
  /// Restores independent, mutable chunks in their original insertion order.
  /// Compiled assets contain default durability only; normal saves use the
  /// snapshot codec and retain their separate durability metadata.
  factory VoxelModel.fromCompiledChunks({
    required int width,
    required int height,
    required int depth,
    required int revision,
    required int durabilityRevision,
    required Iterable<({ChunkKey key, int revision, Uint8List bytes})> chunks,
  }) {
    final result = VoxelModel(width: width, height: height, depth: depth);
    var totalRevision = 0;
    for (final entry in chunks) {
      final key = entry.key;
      final packed = PackedChunkKey.fromKey(key).raw;
      if (key.x < 0 ||
          key.y < 0 ||
          key.z < 0 ||
          key.x * 16 >= width ||
          key.y * 16 >= height ||
          key.z * 16 >= depth ||
          result._chunks.containsKey(packed)) {
        throw const FormatException('Invalid compiled chunk key.');
      }
      final chunk = VoxelChunk.fromCompiledBytes(entry.bytes);
      if (entry.revision < chunk.count) {
        throw const FormatException('Invalid compiled chunk revision.');
      }
      if ((key.x + 1) * 16 > width || (key.y + 1) * 16 > height || (key.z + 1) * 16 > depth) {
        chunk.forEachOccupied((index, _) {
          final local = VoxelLocalIndex(index);
          if (key.x * 16 + local.x >= width || key.y * 16 + local.y >= height || key.z * 16 + local.z >= depth) {
            throw const FormatException('Compiled voxel outside model bounds.');
          }
        });
      }
      chunk.revision = entry.revision;
      result._chunks[packed] = chunk;
      result._setFlatChunk(key.x, key.y, key.z, chunk);
      result._blockCount += chunk.count;
      totalRevision += chunk.revision;
    }
    if (revision != totalRevision || durabilityRevision < result._blockCount) {
      throw const FormatException('Invalid compiled model revisions.');
    }
    return result
      .._revision = revision
      .._lastNonRemovalRevision = revision
      .._durabilityRevision = durabilityRevision;
  }

  /// Builds a fresh model from ordered, byte-indexed nonempty voxel writes.
  /// [populate] runs synchronously; the writer closes on return or failure.
  /// Transparent writes are ignored. Existing models use ordinary edit APIs.
  factory VoxelModel.fromIndexedVoxels({
    required int width,
    required int height,
    required int depth,
    required VoxelPalette palette,
    required void Function(VoxelIndexedWriter writer) populate,
  }) {
    _validateSize(width, height, depth);
    final writer = VoxelIndexedWriter._(width, height, depth, palette);
    try {
      populate(writer);
      return writer._finish();
    } finally {
      writer._close();
    }
  }

  /// Directional face shading multipliers forwarded from [VoxelBoxModel].
  static const List<double> faceTint = VoxelBoxModel.faceTint;

  /// Fills an inclusive voxel box into [out] via [VoxelBoxModel.box].
  static void box(Map<IVec3, Vector3> out, IVec3 from, IVec3 to, Vector3 color, [double jitter = 0.05]) =>
      VoxelBoxModel.box(out, from, to, color, jitter);

  /// Mirrors [src] across X via [VoxelBoxModel.mirrorX].
  static Map<IVec3, Vector3> mirrorX(Map<IVec3, Vector3> src) => VoxelBoxModel.mirrorX(src);

  /// Meshes sparse [voxels] into arrays via [VoxelBoxModel.arrays].
  static VoxelModelArrays? arrays(Map<IVec3, Vector3> voxels, double scale, [Vector3? origin]) =>
      VoxelBoxModel.arrays(voxels, scale, origin);

  VoxelModel({required int width, required int height, required int depth})
    : _width = width,
      _height = height,
      _depth = depth {
    _validateSize(width, height, depth);
    _initFlatChunks();
  }

  int _width, _height, _depth;
  @override
  int get minX => 0;
  @override
  int get minY => 0;
  @override
  int get minZ => 0;
  @override
  int get maxX => _width;
  @override
  int get maxY => _height;
  @override
  int get maxZ => _depth;
  @override
  int get width => _width;
  @override
  int get height => _height;
  @override
  int get depth => _depth;
  int _blockCount = 0;
  int get blockCount => _blockCount;
  int _revision = 0;
  int _lastNonRemovalRevision = 0;
  int _durabilityRevision = 0;
  HashMap<int, int>? _durabilityOverrides;
  Map<VoxelCell, int>? _durabilitySnapshot;

  /// Durability is a positive unsigned 32-bit value for occupied cells.
  static const maxDurability = 0xFFFFFFFF;

  /// Changes when effective cell durability changes, independently of geometry.
  int get durabilityRevision => _durabilityRevision;

  /// Immutable snapshot containing only occupied cells with durability above one.
  Map<VoxelCell, int> get durabilityOverrides {
    final overrides = _durabilityOverrides;
    if (overrides == null) return const <VoxelCell, int>{};
    return _durabilitySnapshot ??= Map.unmodifiable({
      for (final entry in overrides.entries) PackedChunkKey(entry.key).toChunkKey: entry.value,
    });
  }

  int durabilityAt(int x, int y, int z) {
    if (colorAt(x, y, z) == 0) return 0;
    final overrides = _durabilityOverrides;
    return overrides == null ? 1 : overrides[PackedChunkKey.fromCoords(x, y, z).raw] ?? 1;
  }

  static void _validateDurability(int value) {
    if (value < 1 || value > maxDurability) {
      throw RangeError.range(value, 1, maxDurability, 'durability');
    }
  }

  bool setDurability(int x, int y, int z, int value) {
    _validateDurability(value);
    final previous = durabilityAt(x, y, z);
    if (previous == 0 || previous == value) return false;
    _writeDurability(PackedChunkKey.fromCoords(x, y, z).raw, value);
    _durabilityRevision++;
    return true;
  }

  void _writeDurability(int packedCell, int value) {
    _durabilitySnapshot = null;
    if (value > 1) {
      (_durabilityOverrides ??= HashMap<int, int>())[packedCell] = value;
    } else {
      _durabilityOverrides?.remove(packedCell);
      if (_durabilityOverrides?.isEmpty ?? false) _durabilityOverrides = null;
    }
  }

  /// Changes only when cell contents or dimensions change, not on compaction.
  int get revision => _revision;

  /// Later geometry revisions consist entirely of individual occupied-to-empty edits.
  int get lastNonRemovalRevision => _lastNonRemovalRevision;
  static const _maxFlatChunks = 4096;
  final HashMap<int, VoxelChunk> _chunks = HashMap();
  int _chunksX = 0, _chunksY = 0, _chunksZ = 0;
  List<VoxelChunk?>? _flatChunks;
  int _lastChunkKey = -1;
  VoxelChunk? _lastChunk;

  void _initFlatChunks() {
    _chunksX = (_width + 15) >> 4;
    _chunksY = (_height + 15) >> 4;
    _chunksZ = (_depth + 15) >> 4;
    final total = _chunksX * _chunksY * _chunksZ;
    _flatChunks = total > 0 && total <= _maxFlatChunks ? List<VoxelChunk?>.filled(total, null) : null;
  }

  void _rebuildFlatChunks() {
    _initFlatChunks();
    final flat = _flatChunks;
    if (flat == null) return;
    for (final entry in _chunks.entries) {
      final key = PackedChunkKey(entry.key);
      final cx = key.x, cy = key.y, cz = key.z;
      if (cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
        flat[(cy * _chunksZ + cz) * _chunksX + cx] = entry.value;
      }
    }
  }

  void _setFlatChunk(int cx, int cy, int cz, VoxelChunk? chunk) {
    final flat = _flatChunks;
    if (flat != null && cx >= 0 && cx < _chunksX && cy >= 0 && cy < _chunksY && cz >= 0 && cz < _chunksZ) {
      flat[(cy * _chunksZ + cz) * _chunksX + cx] = chunk;
    }
  }

  void _invalidateLastChunk() {
    _lastChunkKey = -1;
    _lastChunk = null;
  }

  VoxelChunk? _chunkByPacked(int packed) {
    if (packed == _lastChunkKey) return _lastChunk;
    final chunk = _chunks[packed];
    _lastChunkKey = packed;
    _lastChunk = chunk;
    return chunk;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelChunk? _chunkAtCoords(int cx, int cy, int cz) {
    final flat = _flatChunks;
    if (flat != null) {
      if (cx < 0 || cx >= _chunksX || cy < 0 || cy >= _chunksY || cz < 0 || cz >= _chunksZ) {
        return null;
      }
      return flat[(cy * _chunksZ + cz) * _chunksX + cx];
    }
    return cx < 0 || cy < 0 || cz < 0 ? null : _chunkByPacked(PackedChunkKey.fromCoords(cx, cy, cz).raw);
  }

  int get chunkCount => _chunks.length;
  Iterable<ChunkKey> get chunkKeys => _chunks.keys.map((raw) => PackedChunkKey(raw).toChunkKey);
  bool hasChunk(ChunkKey key) => hasChunkAt(key.x, key.y, key.z);
  bool hasChunkAt(int cx, int cy, int cz) => _chunkAtCoords(cx, cy, cz) != null;
  bool isChunkFullySolid(ChunkKey key) => _chunkAtCoords(key.x, key.y, key.z)?.isFullySolid ?? false;

  /// Live read-only access for a synchronous scan; reacquire after model edits.
  @override
  VoxelChunkReader? chunkReader(ChunkKey key) => chunkAt(key.x, key.y, key.z);

  @override
  VoxelChunkReader? chunkAt(int cx, int cy, int cz) => _chunkAtCoords(cx, cy, cz);

  /// Source revision, including storage compaction; compare reader identity too
  /// because removing and recreating a chunk starts a new revision sequence.
  int? chunkRevision(ChunkKey key) => chunkRevisionAt(key.x, key.y, key.z);
  int? chunkRevisionAt(int cx, int cy, int cz) => _chunkAtCoords(cx, cy, cz)?.revision;

  /// Sparse entries retain insertion order; other storage scans local indices.
  bool chunkHasSortedEntries(ChunkKey key) => chunkHasSortedEntriesAt(key.x, key.y, key.z);
  bool chunkHasSortedEntriesAt(int cx, int cy, int cz) =>
      _chunkAtCoords(cx, cy, cz)?.storageMode != VoxelStorageMode.sparse;

  void compactChunk(ChunkKey key) {
    if (key.x < 0 || key.y < 0 || key.z < 0) return;
    _chunkByPacked(PackedChunkKey.fromKey(key).raw)?.compact();
  }

  Map<String, Object> get storageStats {
    final modes = {for (final mode in VoxelStorageMode.values) mode.name: 0};
    var bytes = 0;
    for (final chunk in _chunks.values) {
      modes.update(chunk.storageMode.name, (n) => n + 1);
      bytes += chunk.payloadBytes;
    }
    return {'chunks': _chunks.length, 'chunkModes': modes, 'sourcePayloadBytesEstimate': bytes};
  }

  static void _validateSize(int width, int height, int depth) {
    if (width < 1 || height < 1 || depth < 1) {
      throw ArgumentError('All three board dimensions must be positive.');
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool contains(int x, int y, int z) => x >= 0 && x < width && y >= 0 && y < height && z >= 0 && z < depth;

  static ChunkKey chunkOf(int x, int y, int z) => (x: x >> 4, y: y >> 4, z: z >> 4);

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int localIndex(int x, int y, int z) => (x & 15) | ((z & 15) << 4) | ((y & 15) << 8);

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int colorAt(int x, int y, int z) {
    if (!contains(x, y, z)) return 0;
    return _chunkAtCoords(x >> 4, y >> 4, z >> 4)?.get(localIndex(x, y, z)) ?? 0;
  }

  /// Returns only actual changes. Zero / transparent ARGB erases a block.
  bool setBlock(int x, int y, int z, int argb, {int? durability}) {
    if (durability != null) _validateDurability(durability);
    if (!contains(x, y, z)) return false;
    if (argb < 0 || argb > 0xFFFFFFFF) {
      throw ArgumentError.value(argb, 'argb', 'Expected 32-bit ARGB.');
    }
    // This renderer's solid blocks are opaque; empty cells have value zero.
    final color = argb >>> 24 == 0 ? 0 : argb | 0xFF000000;
    final cx = x >> 4, cy = y >> 4, cz = z >> 4;
    final packed = PackedChunkKey.fromCoords(cx, cy, cz).raw;
    final index = localIndex(x, y, z);
    var chunk = _chunkAtCoords(cx, cy, cz);
    final overrides = _durabilityOverrides;
    // Reuse the chunk lookup; ordinary models need no per-cell metadata key.
    final packedCell = overrides != null ? PackedChunkKey.fromCoords(x, y, z).raw : -1;
    final previousOverride = overrides == null ? null : overrides[packedCell];
    if (chunk == null) {
      if (color == 0) return false;
      chunk = VoxelChunk();
      _chunks[packed] = chunk;
      _setFlatChunk(cx, cy, cz, chunk);
      _lastChunkKey = packed;
      _lastChunk = chunk;
    }
    final oldCount = chunk.count;
    final geometryChanged = chunk.set(index, color);
    final countDelta = chunk.count - oldCount;
    final wasOccupied = color == 0 ? countDelta < 0 : countDelta == 0;
    final previousDurability = wasOccupied ? previousOverride ?? 1 : 0;
    final nextDurability = color == 0 ? 0 : durability ?? (wasOccupied ? previousDurability : 1);
    if (geometryChanged) {
      _revision++;
      if (countDelta >= 0) _lastNonRemovalRevision = _revision;
      _blockCount += chunk.count - oldCount;
      if (chunk.count == 0) {
        _chunks.remove(packed);
        _setFlatChunk(cx, cy, cz, null);
        if (_lastChunkKey == packed) _invalidateLastChunk();
      }
    }
    final durabilityChanged = previousDurability != nextDurability;
    if (durabilityChanged) {
      if (nextDurability > 1 || previousOverride != null) {
        _writeDurability(packedCell >= 0 ? packedCell : PackedChunkKey.fromCoords(x, y, z).raw, nextDurability);
      }
      _durabilityRevision++;
    }
    return geometryChanged || durabilityChanged;
  }

  VoxelChange paint(Iterable<VoxelCell> cells, int color) {
    final changed = <ChunkKey>{};
    List<VoxelCell>? tracked = <VoxelCell>[];
    for (final cell in cells) {
      if (setBlock(cell.x, cell.y, cell.z, color)) {
        changed.add(chunkOf(cell.x, cell.y, cell.z));
        if (tracked != null) {
          if (tracked.length < VoxelChange.maxTrackedCells) {
            tracked.add(cell);
          } else {
            tracked = null;
          }
        }
      }
    }
    return VoxelChange(chunks: changed, cells: tracked);
  }

  /// Resizing visits allocated chunks, never the complete empty volume.
  VoxelChange resize({required int width, required int height, required int depth}) {
    _validateSize(width, height, depth);
    if (width == _width && height == _height && depth == _depth) {
      return const VoxelChange();
    }
    final shrinking = width < _width || height < _height || depth < _depth;
    _width = width;
    _height = height;
    _depth = depth;
    _revision++;
    _lastNonRemovalRevision = _revision;
    final changed = <ChunkKey>{};
    if (shrinking) {
      final oldBlockCount = _blockCount;
      final oldOverrideCount = _durabilityOverrides?.length;
      _durabilityOverrides?.removeWhere((packed, _) {
        final cell = PackedChunkKey(packed);
        return !contains(cell.x, cell.y, cell.z);
      });
      if (_durabilityOverrides?.isEmpty ?? false) _durabilityOverrides = null;
      if (oldOverrideCount != _durabilityOverrides?.length) {
        _durabilitySnapshot = null;
      }
      final remove = <int>[];
      for (final entry in _chunks.entries) {
        final packed = entry.key;
        final key = PackedChunkKey(packed).toChunkKey;
        final ox = key.x * 16, oy = key.y * 16, oz = key.z * 16;
        if (ox >= width || oy >= height || oz >= depth) {
          _blockCount -= entry.value.count;
          remove.add(packed);
          changed.add(key);
        } else if (ox + 16 > width || oy + 16 > height || oz + 16 > depth) {
          final chunk = entry.value;
          for (var i = 0; i < voxelChunkVolume; i++) {
            final local = VoxelLocalIndex(i);
            if (ox + local.x >= width || oy + local.y >= height || oz + local.z >= depth) {
              if (chunk.set(i, 0)) {
                _blockCount--;
                changed.add(key);
              }
            }
          }
          if (chunk.count == 0) remove.add(packed);
        }
      }
      for (final packed in remove) {
        _chunks.remove(packed);
      }
      if (remove.isNotEmpty) _invalidateLastChunk();
      if (_blockCount != oldBlockCount) _durabilityRevision++;
    }
    _rebuildFlatChunks();
    return VoxelChange(chunks: changed, resized: true);
  }

  VoxelChange clear() {
    if (_chunks.isEmpty) return const VoxelChange();
    _chunks.clear();
    _flatChunks?.fillRange(0, _flatChunks!.length, null);
    _invalidateLastChunk();
    _durabilityOverrides = null;
    _durabilitySnapshot = null;
    _durabilityRevision++;
    _blockCount = 0;
    _revision++;
    _lastNonRemovalRevision = _revision;
    return const VoxelChange(reset: true);
  }

  /// Replaces dimensions, geometry and durability without replaying cell edits.
  /// Keeps this model's identity and version sequence; all mutable storage is
  /// independent of [source]. Publish the returned reset to document listeners.
  VoxelChange copyFrom(VoxelModel source) {
    if (identical(this, source)) return const VoxelChange();
    final chunks = [for (final entry in source._chunks.entries) MapEntry(entry.key, VoxelChunk.copy(entry.value))];
    final durability = source._durabilityOverrides == null ? null : HashMap<int, int>.of(source._durabilityOverrides!);
    final resized = width != source.width || height != source.height || depth != source.depth;
    _width = source.width;
    _height = source.height;
    _depth = source.depth;
    _chunks
      ..clear()
      ..addEntries(chunks);
    _rebuildFlatChunks();
    _invalidateLastChunk();
    _durabilityOverrides = durability;
    _durabilitySnapshot = null;
    _blockCount = source._blockCount;
    _revision++;
    _lastNonRemovalRevision = _revision;
    _durabilityRevision++;
    return VoxelChange(reset: true, resized: resized);
  }

  VoxelChange fillLayer(int y, int color) {
    return fillLayerRows(y, color, 0, depth);
  }

  VoxelChange fillLayerRows(int y, int color, int firstZ, int endZ) {
    if (y < 0 || y >= height) return const VoxelChange();
    final changed = <ChunkKey>{};
    for (var z = math.max(0, firstZ); z < math.min(depth, endZ); z++) {
      for (var x = 0; x < width; x++) {
        if (setBlock(x, y, z, color)) changed.add(chunkOf(x, y, z));
      }
    }
    return VoxelChange(chunks: changed);
  }

  void compact() {
    for (final chunk in _chunks.values) {
      chunk.compact();
    }
  }

  Iterable<({int x, int y, int z, int color})> get blocks sync* {
    for (final entry in _chunks.entries) {
      final key = PackedChunkKey(entry.key);
      final ox = key.x * 16, oy = key.y * 16, oz = key.z * 16;
      for (final block in entry.value.entries) {
        final local = VoxelLocalIndex(block.index);
        yield (x: ox + local.x, y: oy + local.y, z: oz + local.z, color: block.color);
      }
    }
  }

  /// Iterate one allocated chunk without walking unrelated model data.
  Iterable<({int x, int y, int z, int color})> blocksInChunk(ChunkKey key) sync* {
    if (key.x < 0 || key.y < 0 || key.z < 0) return;
    final chunk = _chunkByPacked(PackedChunkKey.fromKey(key).raw);
    if (chunk == null) return;
    final ox = key.x * 16, oy = key.y * 16, oz = key.z * 16;
    for (final block in chunk.entries) {
      final local = VoxelLocalIndex(block.index);
      yield (x: ox + local.x, y: oy + local.y, z: oz + local.z, color: block.color);
    }
  }

  /// Only the bounded neighborhood needed by one meshing job crosses isolates.
  /// The worker receives a snapshot, never the whole model on every edit.
  Map<ChunkKey, VoxelChunk> regionChunks(ChunkKey region, int size) {
    final result = <ChunkKey, VoxelChunk>{};
    final x0 = math.max(0, region.x * size - 1) >> 4;
    final y0 = math.max(0, region.y * size - 1) >> 4;
    final z0 = math.max(0, region.z * size - 1) >> 4;
    final x1 = math.min((width - 1) >> 4, ((region.x + 1) * size) >> 4);
    final y1 = math.min((height - 1) >> 4, ((region.y + 1) * size) >> 4);
    final z1 = math.min((depth - 1) >> 4, ((region.z + 1) * size) >> 4);
    for (var y = y0; y <= y1; y++) {
      for (var z = z0; z <= z1; z++) {
        for (var x = x0; x <= x1; x++) {
          final chunk = _chunkAtCoords(x, y, z);
          if (chunk != null) result[(x: x, y: y, z: z)] = chunk;
        }
      }
    }
    return result;
  }
}

class _IndexedChunkBuffer {
  final indices = Uint8List(voxelChunkVolume);
  List<int>? order = <int>[];
  int count = 0, revision = 0;
}

/// Temporary indexed import sink, owned and closed by [VoxelModel]. Each chunk
/// gets one byte grid; no placed-voxel object list is retained during loading.
class VoxelIndexedWriter {
  VoxelIndexedWriter._(this._width, this._height, this._depth, this._palette);
  final int _width, _height, _depth;
  final VoxelPalette _palette;
  final _buffers = <ChunkKey, _IndexedChunkBuffer>{};
  var _lastX = -1, _lastY = -1, _lastZ = -1;
  _IndexedChunkBuffer? _last;
  bool _closed = false;

  /// Snapshot for offline asset compilation; never retained by normal imports.
  List<ChunkKey> get chunkInsertionOrder {
    if (_closed) throw StateError('Indexed voxel writer is closed.');
    return List.unmodifiable(_buffers.keys);
  }

  void add(int x, int y, int z, int paletteIndex) {
    if (_closed) throw StateError('Indexed voxel writer is closed.');
    final color = _palette[paletteIndex];
    if (color == 0) return;
    if (x < 0 || y < 0 || z < 0 || x >= _width || y >= _height || z >= _depth) {
      throw RangeError('Indexed voxel is outside model bounds.');
    }
    final cx = x >> 4, cy = y >> 4, cz = z >> 4;
    var buffer = _last;
    if (cx != _lastX || cy != _lastY || cz != _lastZ) {
      buffer = _buffers.putIfAbsent((x: cx, y: cy, z: cz), _IndexedChunkBuffer.new);
      _last = buffer;
      _lastX = cx;
      _lastY = cy;
      _lastZ = cz;
    }
    final index = VoxelModel.localIndex(x, y, z);
    final previous = buffer!.indices[index];
    if (_palette[previous] == color) return;
    if (previous == 0) {
      buffer.count++;
      if (buffer.count <= 48) {
        buffer.order!.add(index);
      } else {
        buffer.order = null;
      }
    }
    buffer.indices[index] = paletteIndex;
    buffer.revision++;
  }

  VoxelModel _finish() {
    final result = VoxelModel(width: _width, height: _height, depth: _depth);
    for (final entry in _buffers.entries) {
      final buffer = entry.value;
      final order = buffer.order;
      final chunk = order == null ? VoxelChunk.fromIndexed(buffer.indices, _palette) : VoxelChunk();
      if (order != null) {
        for (final index in order) {
          chunk.set(index, _palette[buffer.indices[index]]);
        }
      }
      chunk.revision = buffer.revision;
      result._chunks[PackedChunkKey.fromKey(entry.key).raw] = chunk;
      result._setFlatChunk(entry.key.x, entry.key.y, entry.key.z, chunk);
      result._blockCount += buffer.count;
      result._revision += buffer.revision;
    }
    result._durabilityRevision = result._blockCount;
    result._lastNonRemovalRevision = result._revision;
    return result;
  }

  void _close() {
    _closed = true;
    _buffers.clear();
    _last = null;
  }
}
