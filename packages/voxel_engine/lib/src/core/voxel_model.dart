import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart';

import 'bounded_chunk_table.dart';
import 'ivec3.dart';
import 'voxel_box_model.dart';
import 'voxel_chunk.dart';
export 'voxel_chunk.dart';

/// Integer voxel cell coordinate `(x, y, z)`.
typedef VoxelCell = ({int x, int y, int z});

/// Integer chunk coordinate `(x, y, z)` in 16-cell chunk space.
typedef ChunkKey = ({int x, int y, int z});

/// Zero-cost 51-bit packed chunk coordinate key (17 bits/axis, safe on both
/// native 64-bit ints and JavaScript 53-bit numbers; up to 2M cells per axis).
/// Supports non-negative chunk/region coordinates in `[0, 131071]`.
extension type const PackedChunkKey(int raw) {
  static const _stride = 131072; // 1 << 17
  static const _strideSq = _stride * _stride;

  /// Packs non-negative chunk coordinates `([cx], [cy], [cz])` into a 51-bit key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkKey.fromCoords(int cx, int cy, int cz) => PackedChunkKey(cx + (cy + cz * _stride) * _stride);

  /// Packs a [ChunkKey] record into a 51-bit key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkKey.fromKey(ChunkKey key) => PackedChunkKey.fromCoords(key.x, key.y, key.z);

  /// Unpacked chunk X coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get x => raw % _stride;

  /// Unpacked chunk Y coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get y => (raw ~/ _stride) % _stride;

  /// Unpacked chunk Z coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get z => raw ~/ _strideSq;

  /// Unpacks this key into a [ChunkKey] record.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  ChunkKey get toChunkKey => (x: x, y: y, z: z);
}

/// Summary of chunks, cells, and structural flags affected by a [VoxelModel] mutation.
class VoxelChange {
  /// Creates a change record describing affected [chunks], optional [cells], and structural flags.
  const VoxelChange({this.chunks = const {}, this.cells, this.resized = false, this.reset = false});

  /// Chunk keys touched by this mutation.
  final Set<ChunkKey> chunks;

  /// Complete changed-cell list when known; null requires chunk-wide updates.
  /// Every cell must belong to [chunks]. Producers cap this at [maxTrackedCells]
  /// and use null for larger transactions rather than retaining a bulk edit.
  final List<VoxelCell>? cells;

  /// Maximum number of individual cells retained in [cells] before falling back to chunk-wide updates.
  static const maxTrackedCells = 64;

  /// Whether the model dimensions changed.
  final bool resized;

  /// Whether the model contents were cleared or wholesale replaced.
  final bool reset;

  /// Whether this change represents a no-op with no affected chunks or flags.
  bool get isEmpty => chunks.isEmpty && !resized && !reset;
}

/// Read-only chunked voxel grid contract shared by [VoxelModel],
/// [VoxelWorldGrid], and worker snapshot mirrors during raycasting.
abstract interface class VoxelGridReader {
  /// Inclusive minimum X cell coordinate of the grid bounds.
  int get minX;

  /// Inclusive minimum Y cell coordinate of the grid bounds.
  int get minY;

  /// Inclusive minimum Z cell coordinate of the grid bounds.
  int get minZ;

  /// Exclusive maximum X cell coordinate of the grid bounds.
  int get maxX;

  /// Exclusive maximum Y cell coordinate of the grid bounds.
  int get maxY;

  /// Exclusive maximum Z cell coordinate of the grid bounds.
  int get maxZ;

  /// Grid extent along the X axis in cells.
  int get width;

  /// Grid extent along the Y axis in cells.
  int get height;

  /// Grid extent along the Z axis in cells.
  int get depth;

  /// Returns a read-only view of the chunk at [key], or `null` if empty/unloaded.
  VoxelChunkReader? chunkReader(ChunkKey key);

  /// Returns a read-only view of the chunk at `([cx], [cy], [cz])`, or `null` if empty/unloaded.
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
          result._chunks.containsPacked(packed)) {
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
      result._chunks.setAt(key.x, key.y, key.z, chunk);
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

  /// Reconstructs a [VoxelModel] from pre-built ordered [chunks] and metadata
  /// transferred across an isolate boundary.
  factory VoxelModel.fromTransferredChunks({
    required int width,
    required int height,
    required int depth,
    required int revision,
    required int lastNonRemovalRevision,
    required int durabilityRevision,
    required Iterable<({ChunkKey key, VoxelChunk chunk})> chunks,
  }) {
    final result = VoxelModel(width: width, height: height, depth: depth);
    for (final entry in chunks) {
      final key = entry.key;
      result._chunks.setAt(key.x, key.y, key.z, entry.chunk);
      result._blockCount += entry.chunk.count;
    }
    return result
      .._revision = revision
      .._lastNonRemovalRevision = lastNonRemovalRevision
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

  /// Creates an empty bounded voxel model of size `[width] × [height] × [depth]`.
  VoxelModel({required int width, required int height, required int depth})
    : _width = width,
      _height = height,
      _depth = depth,
      _chunks = BoundedChunkTable<VoxelChunk>(width: width, height: height, depth: depth) {
    _validateSize(width, height, depth);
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

  /// Total number of occupied blocks currently in the model.
  int get blockCount => _blockCount;
  int _revision = 0;
  int _lastNonRemovalRevision = 0;
  int _durabilityRevision = 0;
  Map<VoxelCell, int>? _durabilitySnapshot;

  /// Maximum supported extent along any single axis (`131072 * 16 = 2,097,152` cells).
  static const int maxDimension = 131072 * voxelChunkSize;

  /// Durability is a positive unsigned 32-bit value for occupied cells.
  static const maxDurability = 0xFFFFFFFF;

  /// Changes when effective cell durability changes, independently of geometry.
  int get durabilityRevision => _durabilityRevision;

  /// Immutable snapshot containing only occupied cells with durability above one.
  Map<VoxelCell, int> get durabilityOverrides {
    final cached = _durabilitySnapshot;
    if (cached != null) return cached;
    Map<VoxelCell, int>? map;
    for (final entry in _chunks.entries) {
      final chunk = entry.value;
      if (!chunk.hasDurabilityOverrides) continue;
      map ??= <VoxelCell, int>{};
      final key = PackedChunkKey(entry.key);
      final ox = key.x * 16, oy = key.y * 16, oz = key.z * 16;
      for (final dur in chunk.durabilityEntries) {
        final local = VoxelLocalIndex(dur.key);
        map[(x: ox + local.x, y: oy + local.y, z: oz + local.z)] = dur.value;
      }
    }
    return _durabilitySnapshot = map == null ? const <VoxelCell, int>{} : Map.unmodifiable(map);
  }

  /// Returns the durability of the block at `([x], [y], [z])`, or `0` if empty.
  int durabilityAt(int x, int y, int z) {
    if (!contains(x, y, z)) return 0;
    final chunk = _chunkAtCoords(x >> 4, y >> 4, z >> 4);
    if (chunk == null) return 0;
    final index = localIndex(x, y, z);
    if (chunk.get(index) == 0) return 0;
    final override = chunk.durabilityOverrideAt(index);
    return override > 1 ? override : 1;
  }

  static void _validateDurability(int value) {
    if (value < 1 || value > maxDurability) {
      throw RangeError.range(value, 1, maxDurability, 'durability');
    }
  }

  /// Sets the durability of an occupied block at `([x], [y], [z])` to [value].
  ///
  /// Returns `true` if the block was occupied and its durability changed.
  bool setDurability(int x, int y, int z, int value) {
    _validateDurability(value);
    if (!contains(x, y, z)) return false;
    final chunk = _chunkAtCoords(x >> 4, y >> 4, z >> 4);
    if (chunk == null) return false;
    final index = localIndex(x, y, z);
    if (chunk.get(index) == 0) return false;
    final override = chunk.durabilityOverrideAt(index);
    final previous = override > 1 ? override : 1;
    if (previous == value) return false;
    chunk.setDurabilityOverride(index, value);
    _durabilitySnapshot = null;
    _durabilityRevision++;
    return true;
  }

  /// Changes only when cell contents or dimensions change, not on compaction.
  int get revision => _revision;

  /// Later geometry revisions consist entirely of individual occupied-to-empty edits.
  int get lastNonRemovalRevision => _lastNonRemovalRevision;
  final BoundedChunkTable<VoxelChunk> _chunks;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelChunk? _chunkAtCoords(int cx, int cy, int cz) => _chunks.at(cx, cy, cz);

  /// Number of allocated non-empty chunks in the model.
  int get chunkCount => _chunks.length;

  /// Coordinates of all allocated chunks in the model.
  Iterable<ChunkKey> get chunkKeys => _chunks.packedKeys.map((raw) => PackedChunkKey(raw).toChunkKey);

  /// Whether an allocated chunk exists at [key].
  bool hasChunk(ChunkKey key) => hasChunkAt(key.x, key.y, key.z);

  /// Whether an allocated chunk exists at chunk coordinates `([cx], [cy], [cz])`.
  bool hasChunkAt(int cx, int cy, int cz) => _chunkAtCoords(cx, cy, cz) != null;

  /// Whether the chunk at [key] exists and has every cell occupied.
  bool isChunkFullySolid(ChunkKey key) => _chunkAtCoords(key.x, key.y, key.z)?.isFullySolid ?? false;

  /// Live read-only access for a synchronous scan; reacquire after model edits.
  @override
  VoxelChunkReader? chunkReader(ChunkKey key) => chunkAt(key.x, key.y, key.z);

  @override
  VoxelChunkReader? chunkAt(int cx, int cy, int cz) => _chunkAtCoords(cx, cy, cz);

  /// Source revision, including storage compaction; compare reader identity too
  /// because removing and recreating a chunk starts a new revision sequence.
  int? chunkRevision(ChunkKey key) => chunkRevisionAt(key.x, key.y, key.z);

  /// Source revision of the chunk at `([cx], [cy], [cz])`, or `null` if absent.
  int? chunkRevisionAt(int cx, int cy, int cz) => _chunkAtCoords(cx, cy, cz)?.revision;

  /// Sparse entries retain insertion order; other storage scans local indices.
  bool chunkHasSortedEntries(ChunkKey key) => chunkHasSortedEntriesAt(key.x, key.y, key.z);

  /// Whether the chunk at `([cx], [cy], [cz])` iterates cells in local-index order.
  bool chunkHasSortedEntriesAt(int cx, int cy, int cz) =>
      _chunkAtCoords(cx, cy, cz)?.storageMode != VoxelStorageMode.sparse;

  /// Compacts the backing storage of the chunk at [key], if allocated.
  void compactChunk(ChunkKey key) {
    if (key.x < 0 || key.y < 0 || key.z < 0) return;
    _chunkAtCoords(key.x, key.y, key.z)?.compact();
  }

  /// Diagnostic summary of allocated chunk counts, storage modes, and payload bytes.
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
    if (width > maxDimension || height > maxDimension || depth > maxDimension) {
      throw ArgumentError('Board dimensions must not exceed $maxDimension cells.');
    }
  }

  /// Whether cell `([x], [y], [z])` lies within the model bounds.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool contains(int x, int y, int z) => x >= 0 && x < width && y >= 0 && y < height && z >= 0 && z < depth;

  /// Returns the [ChunkKey] containing cell `([x], [y], [z])`.
  static ChunkKey chunkOf(int x, int y, int z) => (x: x >> 4, y: y >> 4, z: z >> 4);

  /// Returns the 12-bit chunk-local cell index for `([x], [y], [z])`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int localIndex(int x, int y, int z) => (x & 15) | ((z & 15) << 4) | ((y & 15) << 8);

  /// Returns the packed ARGB color at `([x], [y], [z])`, or `0` if empty or out of bounds.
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
    final index = localIndex(x, y, z);
    var chunk = _chunkAtCoords(cx, cy, cz);
    if (chunk == null) {
      if (color == 0) return false;
      chunk = VoxelChunk();
      _chunks.setAt(cx, cy, cz, chunk);
    }
    final previousOverride = chunk.durabilityOverrideAt(index);
    final oldCount = chunk.count;
    final geometryChanged = chunk.set(index, color);
    final countDelta = chunk.count - oldCount;
    final wasOccupied = color == 0 ? countDelta < 0 : countDelta == 0;
    final previousDurability = wasOccupied ? (previousOverride > 1 ? previousOverride : 1) : 0;
    final nextDurability = color == 0 ? 0 : durability ?? (wasOccupied ? previousDurability : 1);
    if (geometryChanged) {
      _revision++;
      if (countDelta >= 0) _lastNonRemovalRevision = _revision;
      _blockCount += countDelta;
      if (chunk.count == 0) {
        _chunks.removeAt(cx, cy, cz);
      }
    }
    final durabilityChanged = previousDurability != nextDurability;
    if (durabilityChanged) {
      if (color != 0 && (nextDurability > 1 || previousOverride > 1)) {
        chunk.setDurabilityOverride(index, nextDurability);
      }
      if (nextDurability > 1 || previousOverride > 1) {
        _durabilitySnapshot = null;
      }
      _durabilityRevision++;
    }
    return geometryChanged || durabilityChanged;
  }

  /// Paints every cell in [cells] with [color] and returns the resulting [VoxelChange].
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
      var overridesChanged = false;
      final remove = <int>[];
      for (final entry in _chunks.entries) {
        final packed = entry.key;
        final key = PackedChunkKey(packed).toChunkKey;
        final ox = key.x * 16, oy = key.y * 16, oz = key.z * 16;
        if (ox >= width || oy >= height || oz >= depth) {
          _blockCount -= entry.value.count;
          if (entry.value.hasDurabilityOverrides) overridesChanged = true;
          remove.add(packed);
          changed.add(key);
        } else if (ox + 16 > width || oy + 16 > height || oz + 16 > depth) {
          final chunk = entry.value;
          if (chunk.storageMode == VoxelStorageMode.sparse) {
            final outOfBounds = <int>[];
            chunk.forEachOccupied((i, _) {
              final local = VoxelLocalIndex(i);
              if (ox + local.x >= width || oy + local.y >= height || oz + local.z >= depth) {
                outOfBounds.add(i);
              }
            });
            if (outOfBounds.isNotEmpty) {
              for (final i in outOfBounds) {
                if (chunk.durabilityOverrideAt(i) > 1) overridesChanged = true;
                if (chunk.set(i, 0)) {
                  _blockCount--;
                }
              }
              changed.add(key);
            }
          } else {
            for (var i = 0; i < voxelChunkVolume; i++) {
              final local = VoxelLocalIndex(i);
              if (ox + local.x >= width || oy + local.y >= height || oz + local.z >= depth) {
                if (chunk.durabilityOverrideAt(i) > 1) overridesChanged = true;
                if (chunk.set(i, 0)) {
                  _blockCount--;
                  changed.add(key);
                }
              }
            }
          }
          if (chunk.count == 0) remove.add(packed);
        }
      }
      for (final packed in remove) {
        _chunks.removePacked(packed);
      }
      if (overridesChanged) _durabilitySnapshot = null;
      if (_blockCount != oldBlockCount) _durabilityRevision++;
    }
    _chunks.resize(width, height, depth);
    return VoxelChange(chunks: changed, resized: true);
  }

  /// Removes all blocks and durability overrides from the model.
  VoxelChange clear() {
    if (_chunks.isEmpty) return const VoxelChange();
    _chunks.clear();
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
    final resized = width != source.width || height != source.height || depth != source.depth;
    _width = source.width;
    _height = source.height;
    _depth = source.depth;
    _chunks.replaceAll(chunks, width: _width, height: _height, depth: _depth);
    _durabilitySnapshot = null;
    _blockCount = source._blockCount;
    _revision++;
    _lastNonRemovalRevision = _revision;
    _durabilityRevision++;
    return VoxelChange(reset: true, resized: resized);
  }

  /// Fills the entire horizontal layer [y] with [color].
  VoxelChange fillLayer(int y, int color) {
    return fillLayerRows(y, color, 0, depth);
  }

  /// Fills rows `[firstZ, endZ)` of horizontal layer [y] with [color].
  VoxelChange fillLayerRows(int y, int color, int firstZ, int endZ) {
    if (color < 0 || color > 0xFFFFFFFF) {
      throw ArgumentError.value(color, 'color', 'Expected 32-bit ARGB.');
    }
    final normalized = color >>> 24 == 0 ? 0 : color | 0xFF000000;
    final z0 = math.max(0, firstZ);
    final z1 = math.min(depth, endZ);
    if (y < 0 || y >= height || z0 >= z1) return const VoxelChange();

    final cy = y >> 4;
    final localY = (y & 15) << 8;
    final cz0 = z0 >> 4;
    final cz1 = (z1 - 1) >> 4;
    final cx1 = (width - 1) >> 4;
    final changed = <ChunkKey>{};

    for (var cz = cz0; cz <= cz1; cz++) {
      final lzStart = cz == cz0 ? (z0 & 15) : 0;
      final lzEnd = cz == cz1 ? ((z1 - 1) & 15) + 1 : 16;
      for (var cx = 0; cx <= cx1; cx++) {
        final lxEnd = cx == cx1 ? ((width - 1) & 15) + 1 : 16;
        var chunk = _chunkAtCoords(cx, cy, cz);
        if (chunk == null) {
          if (normalized == 0) continue;
          chunk = VoxelChunk();
          _chunks.setAt(cx, cy, cz, chunk);
        } else if (chunk.storageMode == VoxelStorageMode.uniform && chunk.get(0) == normalized) {
          continue;
        }
        var tileChanged = false;
        if (normalized == 0) {
          final checkOverrides = chunk.hasDurabilityOverrides;
          for (var lz = lzStart; lz < lzEnd; lz++) {
            final rowBase = localY | (lz << 4);
            for (var lx = 0; lx < lxEnd; lx++) {
              final index = rowBase | lx;
              if (checkOverrides && chunk.durabilityOverrideAt(index) > 1) {
                _durabilitySnapshot = null;
              }
              if (chunk.set(index, 0)) {
                _revision++;
                _blockCount--;
                _durabilityRevision++;
                tileChanged = true;
              }
            }
          }
          if (chunk.count == 0) {
            _chunks.removeAt(cx, cy, cz);
          }
        } else {
          for (var lz = lzStart; lz < lzEnd; lz++) {
            final rowBase = localY | (lz << 4);
            for (var lx = 0; lx < lxEnd; lx++) {
              final index = rowBase | lx;
              final oldCount = chunk.count;
              if (chunk.set(index, normalized)) {
                _revision++;
                _lastNonRemovalRevision = _revision;
                if (chunk.count > oldCount) {
                  _blockCount++;
                  _durabilityRevision++;
                }
                tileChanged = true;
              }
            }
          }
        }
        if (tileChanged) changed.add((x: cx, y: cy, z: cz));
      }
    }
    return VoxelChange(chunks: changed);
  }

  /// Compacts the backing storage of every allocated chunk in the model.
  void compact() {
    for (final chunk in _chunks.values) {
      chunk.compact();
    }
  }

  /// Lazily iterates over all occupied `(x, y, z, color)` blocks in the model.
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
    final chunk = _chunkAtCoords(key.x, key.y, key.z);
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

  /// Writes [paletteIndex] at `([x], [y], [z])`, skipping transparent entries.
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
      result._chunks.setAt(entry.key.x, entry.key.y, entry.key.z, chunk);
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
