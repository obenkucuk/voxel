import 'dart:collection';
import 'dart:typed_data';

/// Edge length of a cubic voxel chunk (`16` cells).
const voxelChunkSize = 16;

/// Total cell count of a cubic voxel chunk (`16 × 16 × 16 = 4096`).
const voxelChunkVolume = 4096;

/// Zero-cost wrapper for a packed 12-bit chunk-local cell index (`0..4095`).
extension type const VoxelLocalIndex(int raw) {
  /// Packs chunk-local coordinates `([x], [y], [z])` in `0..15` into a 12-bit index.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory VoxelLocalIndex.fromCoords(int x, int y, int z) =>
      VoxelLocalIndex((x & 15) | ((z & 15) << 4) | ((y & 15) << 8));

  /// Unpacked local X coordinate (`0..15`).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get x => raw & 15;

  /// Unpacked local Y coordinate (`0..15`).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get y => raw >> 8;

  /// Unpacked local Z coordinate (`0..15`).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get z => (raw >> 4) & 15;
}

/// Internal backing representation of a [VoxelChunk].
enum VoxelStorageMode {
  /// Chunk contains zero occupied cells.
  empty,

  /// All 4096 cells share one non-zero color value.
  uniform,

  /// Occupied cells are stored in a sparse map (`<= 48` cells).
  sparse,

  /// Cells are stored as 8-bit indices into a local palette of up to 256 colors.
  palette,

  /// Cells are stored directly as a 4096-entry 32-bit color array.
  direct,
}

/// Immutable normalized ARGB palette for byte-indexed imports. Index zero is
/// empty; transparent entries are skipped and other entries become opaque.
final class VoxelPalette {
  /// Creates a normalized ARGB palette from `1..256` [source] colors with index `0` empty.
  factory VoxelPalette(List<int> source) {
    if (source.isEmpty || source.length > 256) {
      throw ArgumentError('Indexed palettes require 1 to 256 entries.');
    }
    final colors = Uint32List(source.length);
    for (var i = 0; i < source.length; i++) {
      final color = source[i];
      if (color < 0 || color > 0xffffffff) {
        throw ArgumentError.value(color, 'palette', 'Expected 32-bit ARGB.');
      }
      colors[i] = color >>> 24 == 0 ? 0 : color | 0xff000000;
    }
    if (colors[0] != 0) {
      throw ArgumentError('Palette index zero must be empty.');
    }
    return VoxelPalette._(colors);
  }

  VoxelPalette._(this._colors);
  final Uint32List _colors;

  /// Number of entries in this palette.
  int get length => _colors.length;

  /// Returns the normalized ARGB color at [index].
  int operator [](int index) => _colors[index];
}

/// Compact 1-bit cell occupancy (128 × uint32 = 512 B) + 4×4×4 coarse
/// sub-block occupancy (2 × uint32 = 8 B) for hierarchical empty-space skipping.
final class VoxelChunkOccupancy {
  /// Creates an occupancy bitmask pair from [cells] and [coarse4].
  const VoxelChunkOccupancy(this.cells, this.coarse4);

  /// 4096 bits indexed by `VoxelLocalIndex.raw`.
  final Uint32List cells;

  /// 64 bits indexed by `((y >> 2) << 4) | ((z >> 2) << 2) | (x >> 2)`.
  final Uint32List coarse4;
}

/// Read-only interface over a single `16 × 16 × 16` voxel chunk.
abstract interface class VoxelChunkReader {
  /// Returns the packed color or block value at chunk-local [index], or `0` if empty.
  int get(int index);

  /// Whether every cell in this chunk is non-zero.
  bool get isFullySolid;

  /// Lazy occupancy bitmasks for partial chunks, or `null` when empty or fully solid.
  VoxelChunkOccupancy? get occupancy;

  /// Invokes [visit] for each occupied cell in this chunk.
  void forEachOccupied(void Function(int index, int color) visit);
}

/// Mutable source storage. Palette reference counts reclaim unused slots in
/// O(1), so repainting one cell cannot grow the palette indefinitely.
final class VoxelChunk implements VoxelChunkReader {
  Map<int, int>? _sparse = {};
  Uint8List? _indices;
  Uint32List? _direct;
  Uint32List? _palette;
  int _paletteLength = 0;
  Map<int, int>? _colorIndices;
  Uint16List? _uses;
  final _freePalette = <int>[];
  int? _uniform;
  Map<int, int>? _durability;

  /// Number of occupied non-zero cells in this chunk.
  int count = 0;

  /// Monotonically increasing mutation counter for this chunk.
  int revision = 0;
  int _colorWriteRevision = 0;

  /// Monotonically increasing counter incremented only when a non-zero color is
  /// written to a cell (remapping/removals to `0` or `compact()` leave it
  /// unchanged).
  int get colorWriteRevision => _colorWriteRevision;

  VoxelChunkOccupancy? _occupancy;
  Uint8List? _coarse4Counts;

  @override
  VoxelChunkOccupancy? get occupancy {
    if (count == 0 || isFullySolid) return null;
    final cached = _occupancy;
    if (cached != null) return cached;
    final cells = Uint32List(128);
    final coarse4 = Uint32List(2);
    final counts = Uint8List(64);
    final sparse = _sparse;
    if (sparse != null) {
      for (final i in sparse.keys) {
        cells[i >> 5] |= 1 << (i & 31);
        final sub = ((i >> 10) << 4) | (((i >> 6) & 3) << 2) | ((i >> 2) & 3);
        if (counts[sub]++ == 0) coarse4[sub >> 5] |= 1 << (sub & 31);
      }
    } else if (_direct != null) {
      final direct = _direct!;
      for (var i = 0; i < voxelChunkVolume; i++) {
        if (direct[i] != 0) {
          cells[i >> 5] |= 1 << (i & 31);
          final sub = ((i >> 10) << 4) | (((i >> 6) & 3) << 2) | ((i >> 2) & 3);
          if (counts[sub]++ == 0) coarse4[sub >> 5] |= 1 << (sub & 31);
        }
      }
    } else if (_indices != null) {
      final indices = _indices!;
      for (var i = 0; i < voxelChunkVolume; i++) {
        if (indices[i] != 0) {
          cells[i >> 5] |= 1 << (i & 31);
          final sub = ((i >> 10) << 4) | (((i >> 6) & 3) << 2) | ((i >> 2) & 3);
          if (counts[sub]++ == 0) coarse4[sub >> 5] |= 1 << (sub & 31);
        }
      }
    }
    _coarse4Counts = counts;
    return _occupancy = VoxelChunkOccupancy(cells, coarse4);
  }

  /// Creates an empty mutable voxel chunk.
  VoxelChunk();

  /// Builds compact chunk storage directly from 4096 block ID bytes (`0..255`)
  /// indexed in `VoxelLocalIndex.raw` (`x | (z << 4) | (y << 8)`) order.
  /// Air-only returns an empty chunk; single non-zero fills return uniform storage;
  /// <= 48 occupied cells return sparse storage; denser sections build a compact
  /// local palette.
  factory VoxelChunk.fromBlockIds(Uint8List source, {int offset = 0}) {
    if (offset < 0 || offset + voxelChunkVolume > source.length) {
      throw RangeError('Expected $voxelChunkVolume bytes from offset $offset (length ${source.length}).');
    }
    final first = source[offset];
    var allSame = true;
    for (var i = 1; i < voxelChunkVolume; i++) {
      if (source[offset + i] != first) {
        allSame = false;
        break;
      }
    }
    if (allSame) {
      return first == 0 ? VoxelChunk() : VoxelChunk.uniform(first);
    }
    final indices = Uint8List(voxelChunkVolume);
    final remap = Uint8List(256);
    final resolved = Uint8List(256)..[0] = 1;
    final paletteBuf = Uint32List(256);
    var paletteLength = 1;
    final uses = Uint16List(256);
    var count = 0;
    for (var i = 0; i < voxelChunkVolume; i++) {
      final id = source[offset + i];
      var local = remap[id];
      if (resolved[id] == 0) {
        local = paletteLength;
        paletteBuf[paletteLength++] = id;
        remap[id] = local;
        resolved[id] = 1;
      }
      indices[i] = local;
      uses[local]++;
      if (local != 0) count++;
    }
    if (count == 0) {
      return VoxelChunk();
    }
    if (count <= 48) {
      final result = VoxelChunk();
      for (var i = 0; i < voxelChunkVolume; i++) {
        final local = indices[i];
        if (local != 0) result.set(i, paletteBuf[local]);
      }
      return result;
    }
    if (count == voxelChunkVolume && paletteLength == 2) {
      return VoxelChunk.uniform(paletteBuf[1]);
    }
    return VoxelChunk()
      .._sparse = null
      .._indices = indices
      .._palette = (Uint32List(paletteLength)..setRange(0, paletteLength, paletteBuf))
      .._paletteLength = paletteLength
      .._uses = uses.sublist(0, paletteLength)
      ..count = count;
  }

  /// Creates a paletted [VoxelChunk] directly from prevalidated [palette],
  /// [indices], [uses], and occupied [count], taking ownership of the arrays.
  factory VoxelChunk.fromRawPalette({
    required Uint32List palette,
    required Uint8List indices,
    required Uint16List uses,
    required int count,
  }) {
    if (palette.length < 2 || palette.length > 256) {
      throw ArgumentError.value(palette.length, 'palette', 'Expected 2 to 256 entries.');
    }
    if (indices.length != voxelChunkVolume) {
      throw ArgumentError.value(indices.length, 'indices', 'Expected $voxelChunkVolume entries.');
    }
    if (uses.length != palette.length) {
      throw ArgumentError.value(uses.length, 'uses', 'Expected ${palette.length} entries.');
    }
    if (count <= 0 || count > voxelChunkVolume) {
      throw RangeError.range(count, 1, voxelChunkVolume, 'count');
    }
    final chunk = VoxelChunk()
      .._sparse = null
      .._indices = indices
      .._palette = palette
      .._paletteLength = palette.length
      .._uses = uses
      ..count = count;
    for (var i = 1; i < palette.length; i++) {
      if (uses[i] == 0) {
        palette[i] = 0;
        chunk._freePalette.add(i);
      }
    }
    return chunk;
  }

  /// Creates a direct-storage [VoxelChunk] from 4096 32-bit ARGB [cells],
  /// taking ownership of the array.
  factory VoxelChunk.fromDirect(Uint32List cells, {int? count}) {
    if (cells.length != voxelChunkVolume) {
      throw ArgumentError.value(cells.length, 'cells', 'Expected $voxelChunkVolume entries.');
    }
    int resolvedCount;
    if (count != null) {
      if (count < 0 || count > voxelChunkVolume) {
        throw RangeError.range(count, 0, voxelChunkVolume, 'count');
      }
      resolvedCount = count;
    } else {
      resolvedCount = 0;
      for (var i = 0; i < voxelChunkVolume; i++) {
        if (cells[i] != 0) resolvedCount++;
      }
    }
    if (resolvedCount == 0) return VoxelChunk();
    return VoxelChunk()
      .._sparse = null
      .._direct = cells
      ..count = resolvedCount;
  }

  /// Decodes wire-format [bytes] produced by [snapshotBytes] into an independent
  /// mutable [VoxelChunk], preserving sparse order and palette slots.
  factory VoxelChunk.fromSnapshotBytes(Uint8List bytes) {
    if (bytes.length < 12 || (bytes.length & 3) != 0) {
      throw const FormatException('Invalid chunk snapshot size.');
    }
    final aligned = (bytes.offsetInBytes & 3) == 0 ? bytes : Uint8List.fromList(bytes);
    final words = Uint32List.view(aligned.buffer, aligned.offsetInBytes, aligned.length >> 2);
    if (words[0] >= VoxelStorageMode.values.length) {
      throw const FormatException('Unknown chunk snapshot mode.');
    }
    final mode = VoxelStorageMode.values[words[0]];
    final aux = words[1];
    final count = words[2];
    final expected =
        12 +
        switch (mode) {
          VoxelStorageMode.sparse => aux * 8,
          VoxelStorageMode.palette => aux * 4 + voxelChunkVolume,
          VoxelStorageMode.direct => voxelChunkVolume * 4,
          _ => 0,
        };
    if (aligned.length != expected ||
        count > voxelChunkVolume ||
        (mode == VoxelStorageMode.palette && (aux < 1 || aux > 256))) {
      throw const FormatException('Invalid chunk snapshot payload.');
    }
    switch (mode) {
      case VoxelStorageMode.empty:
        return VoxelChunk();
      case VoxelStorageMode.uniform:
        return VoxelChunk.uniform(aux);
      case VoxelStorageMode.sparse:
        final sparse = <int, int>{};
        for (var i = 3; i < words.length; i += 2) {
          final index = words[i];
          if (index >= voxelChunkVolume) {
            throw const FormatException('Invalid sparse cell index.');
          }
          sparse[index] = words[i + 1];
        }
        return VoxelChunk()
          .._sparse = sparse
          ..count = count;
      case VoxelStorageMode.palette:
        final palette = Uint32List.fromList(Uint32List.sublistView(words, 3, 3 + aux));
        final indices = Uint8List.fromList(Uint8List.sublistView(aligned, 12 + aux * 4));
        final uses = Uint16List(aux);
        for (var i = 0; i < indices.length; i++) {
          final slot = indices[i];
          if (slot >= aux) {
            throw const FormatException('Invalid palette index.');
          }
          uses[slot]++;
        }
        final result = VoxelChunk()
          .._sparse = null
          .._indices = indices
          .._palette = palette
          .._paletteLength = aux
          .._uses = uses
          ..count = count;
        for (var i = 1; i < aux; i++) {
          if (uses[i] == 0) {
            palette[i] = 0;
            result._freePalette.add(i);
          }
        }
        return result;
      case VoxelStorageMode.direct:
        return VoxelChunk()
          .._sparse = null
          .._direct = Uint32List.fromList(Uint32List.sublistView(words, 3))
          ..count = count;
    }
  }

  /// Portable compiled-asset storage; owns all decoded mutable buffers.
  factory VoxelChunk.fromCompiledBytes(Uint8List bytes) {
    if (bytes.length < 12) throw const FormatException('Short chunk');
    final data = ByteData.sublistView(bytes);
    int word(int offset) => data.getUint32(offset, Endian.little);
    final mode = word(0), aux = word(4), count = word(8);
    bool opaque(int color) => color >>> 24 == 255;
    if (count == 0 || count > voxelChunkVolume) {
      throw const FormatException('Count');
    }
    if (mode == 1) {
      if (bytes.length != 12 || count != voxelChunkVolume || !opaque(aux)) {
        throw const FormatException('Uniform');
      }
      return VoxelChunk.uniform(aux);
    }
    if (mode == 2) {
      if (aux != count || count > 48 || bytes.length != 12 + count * 8) {
        throw const FormatException('Sparse');
      }
      final result = VoxelChunk();
      for (var i = 0; i < count; i++) {
        final index = word(12 + i * 8), color = word(16 + i * 8);
        if (index >= voxelChunkVolume || !opaque(color) || result.get(index) != 0) {
          throw const FormatException('Sparse cell');
        }
        result.set(index, color);
      }
      return result;
    }
    if (mode != 3 || aux < 2 || aux > 256 || count <= 48 || bytes.length != 12 + aux * 4 + voxelChunkVolume) {
      throw const FormatException('Palette');
    }
    final palette = Uint32List(aux);
    final seen = aux > 16 ? HashSet<int>() : null;
    for (var i = 0; i < aux; i++) {
      final color = word(12 + i * 4);
      if (i == 0 ? color != 0 : !opaque(color)) {
        throw const FormatException('Palette color');
      }
      if (seen != null) {
        if (!seen.add(color)) throw const FormatException('Palette color');
      } else {
        for (var j = 0; j < i; j++) {
          if (palette[j] == color) throw const FormatException('Palette color');
        }
      }
      palette[i] = color;
    }
    final indices = Uint8List.fromList(Uint8List.sublistView(bytes, 12 + aux * 4));
    final uses = Uint16List(aux);
    for (var i = 0; i < indices.length; i++) {
      final index = indices[i];
      if (index >= aux) throw const FormatException('Palette index');
      uses[index]++;
    }
    if (voxelChunkVolume - uses[0] != count) {
      throw const FormatException('Palette occupancy');
    }
    for (var i = 1; i < aux; i++) {
      if (uses[i] == 0) throw const FormatException('Palette occupancy');
    }
    return VoxelChunk()
      .._sparse = null
      .._indices = indices
      .._palette = palette
      .._paletteLength = aux
      .._uses = uses
      ..count = count;
  }

  /// Encodes this chunk into little-endian compiled-asset bytes.
  Uint8List compiledBytes() {
    final mode = storageMode;
    if (mode == VoxelStorageMode.direct || count == 0) {
      throw ArgumentError('Compiled assets require compact nonempty VOX chunks');
    }
    if (mode == VoxelStorageMode.palette && _freePalette.isNotEmpty) {
      return (VoxelChunk.copy(this)..compact()).compiledBytes();
    }
    final bytes = snapshotBytes();
    final data = ByteData.sublistView(bytes);
    // Wire snapshots use host endian. Archive numeric fields are explicitly LE;
    // the last 4096 bytes in paletted storage are indices and are never swapped.
    final numericLength = bytes.length - (mode == VoxelStorageMode.palette ? voxelChunkVolume : 0);
    for (var i = 0; i < numericLength; i += 4) {
      data.setUint32(i, data.getUint32(i, Endian.host), Endian.little);
    }
    data.setUint32(0, switch (mode) {
      VoxelStorageMode.uniform => 1,
      VoxelStorageMode.sparse => 2,
      VoxelStorageMode.palette => 3,
      _ => throw ArgumentError('Unsupported compiled chunk storage'),
    }, Endian.little);
    return bytes;
  }

  /// Copies a complete indexed grid into independent compact storage. Sparse
  /// grids scan in local-index order; import writers preserve their own sparse
  /// insertion order instead. Palette aliases and transparent entries collapse.
  factory VoxelChunk.fromIndexed(Uint8List source, VoxelPalette colors) {
    if (source.length != voxelChunkVolume) {
      throw ArgumentError('Expected one complete indexed chunk.');
    }
    final indices = Uint8List(voxelChunkVolume);
    final remap = Uint8List(256), resolved = Uint8List(256)..[0] = 1;
    final paletteBuf = Uint32List(256);
    var paletteLength = 1;
    final lookup = HashMap<int, int>()..[0] = 0;
    final uses = Uint16List(256);
    var count = 0;
    for (var i = 0; i < voxelChunkVolume; i++) {
      final global = source[i];
      var local = remap[global];
      if (resolved[global] == 0) {
        final color = colors[global];
        var existing = lookup[color];
        if (existing == null) {
          existing = paletteLength;
          paletteBuf[paletteLength++] = color;
          lookup[color] = existing;
        }
        local = existing;
        remap[global] = local;
        resolved[global] = 1;
      }
      indices[i] = local;
      uses[local]++;
      if (local != 0) count++;
    }
    if (count <= 48) {
      final result = VoxelChunk();
      for (var i = 0; i < voxelChunkVolume; i++) {
        if (indices[i] != 0) result.set(i, paletteBuf[indices[i]]);
      }
      return result;
    }
    if (count == voxelChunkVolume && paletteLength == 2) {
      return VoxelChunk.uniform(paletteBuf[1]);
    }
    return VoxelChunk()
      .._sparse = null
      .._indices = indices
      .._palette = (Uint32List(paletteLength)..setRange(0, paletteLength, paletteBuf))
      .._paletteLength = paletteLength
      .._uses = uses.sublist(0, paletteLength)
      ..count = count;
  }

  /// Independent storage copy, retaining sparse order and palette free slots.
  VoxelChunk.copy(VoxelChunk source)
    : _sparse = source._sparse == null ? null : Map.of(source._sparse!),
      _indices = source._indices == null ? null : Uint8List.fromList(source._indices!),
      _direct = source._direct == null ? null : Uint32List.fromList(source._direct!),
      _palette = source._palette == null ? null : Uint32List.fromList(source._palette!),
      _paletteLength = source._paletteLength,
      _colorIndices = null,
      _uses = source._uses == null ? null : Uint16List.fromList(source._uses!),
      _uniform = source._uniform,
      _durability = source._durability == null ? null : Map<int, int>.of(source._durability!),
      count = source.count,
      revision = source.revision,
      _colorWriteRevision = source._colorWriteRevision {
    _freePalette.addAll(source._freePalette);
  }

  /// Creates a chunk uniformly filled with [color].
  VoxelChunk.uniform(int color) {
    _sparse = null;
    _uniform = color;
    count = color == 0 ? 0 : voxelChunkVolume;
  }

  /// Current internal storage representation of this chunk.
  VoxelStorageMode get storageMode => count == 0
      ? VoxelStorageMode.empty
      : _uniform != null
      ? VoxelStorageMode.uniform
      : _sparse != null
      ? VoxelStorageMode.sparse
      : _direct != null
      ? VoxelStorageMode.direct
      : VoxelStorageMode.palette;

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool get isFullySolid => count == voxelChunkVolume;

  /// Numeric payload estimate; Dart collection/object overhead is additional.
  int get payloadBytes => _uniform != null
      ? 4
      : _sparse != null
      ? _sparse!.length * 8
      : _direct?.lengthInBytes ?? (_indices!.lengthInBytes + _paletteLength * 4 + _uses!.lengthInBytes);

  /// Whether this chunk contains any per-cell durability overrides above one.
  bool get hasDurabilityOverrides => _durability != null;

  /// Number of cells in this chunk with durability overrides above one.
  int get durabilityPayloadCount => _durability?.length ?? 0;

  /// Iterates over `(localIndex, durability)` overrides above one in this chunk.
  Iterable<MapEntry<int, int>> get durabilityEntries =>
      _durability?.entries ?? const Iterable<MapEntry<int, int>>.empty();

  /// Returns the durability override (`> 1`) at chunk-local [localIndex], or `0` if none.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int durabilityOverrideAt(int localIndex) => _durability?[localIndex] ?? 0;

  /// Sets or clears the durability override at chunk-local [localIndex].
  ///
  /// Values `> 1` store an explicit override; values `<= 1` clear any override.
  void setDurabilityOverride(int localIndex, int value) {
    if (value > 1) {
      (_durability ??= <int, int>{})[localIndex] = value;
    } else {
      _durability?.remove(localIndex);
      if (_durability?.isEmpty ?? false) _durability = null;
    }
  }

  /// Removes all per-cell durability overrides from this chunk.
  void clearDurabilityOverrides() {
    _durability = null;
  }

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get(int index) {
    if (_uniform != null) return _uniform!;
    if (_sparse != null) return _sparse![index] ?? 0;
    if (_direct != null) return _direct![index];
    return _palette![_indices![index]];
  }

  /// Sets chunk-local cell [index] to [color], returning `true` if the value changed.
  bool set(int index, int color) {
    final previous = get(index);
    if (previous == color) return false;
    revision++;
    if (color != 0) _colorWriteRevision++;
    if (_uniform != null) _expandUniform();
    if (previous == 0) {
      count++;
      final occ = _occupancy;
      if (occ != null) {
        if (count == voxelChunkVolume) {
          _occupancy = null;
          _coarse4Counts = null;
        } else {
          occ.cells[index >> 5] |= 1 << (index & 31);
          final sub = ((index >> 10) << 4) | (((index >> 6) & 3) << 2) | ((index >> 2) & 3);
          if (_coarse4Counts![sub]++ == 0) {
            occ.coarse4[sub >> 5] |= 1 << (sub & 31);
          }
        }
      }
    } else if (color == 0) {
      count--;
      _durability?.remove(index);
      if (_durability?.isEmpty ?? false) _durability = null;
      final occ = _occupancy;
      if (occ != null) {
        if (count == 0) {
          _occupancy = null;
          _coarse4Counts = null;
        } else {
          occ.cells[index >> 5] &= ~(1 << (index & 31));
          final sub = ((index >> 10) << 4) | (((index >> 6) & 3) << 2) | ((index >> 2) & 3);
          if (--_coarse4Counts![sub] == 0) {
            occ.coarse4[sub >> 5] &= ~(1 << (sub & 31));
          }
        }
      }
    }
    final sparse = _sparse;
    if (sparse != null) {
      if (color == 0) {
        sparse.remove(index);
      } else {
        sparse[index] = color;
      }
      if (sparse.length > 48) _promoteSparse();
    } else if (_direct != null) {
      _direct![index] = color;
    } else {
      var palette = _palette!;
      var uses = _uses!;
      final colorIndices = _ensureColorIndices();
      final oldIndex = _indices![index];
      uses[oldIndex]--;
      if (oldIndex != 0 && uses[oldIndex] == 0) {
        colorIndices.remove(palette[oldIndex]);
        palette[oldIndex] = 0;
        _freePalette.add(oldIndex);
      }
      var next = colorIndices[color];
      if (next == null) {
        if (_freePalette.isNotEmpty) {
          next = _freePalette.removeLast();
          palette[next] = color;
        } else if (_paletteLength < 256) {
          next = _paletteLength;
          if (next == palette.length) {
            final nextCap = (palette.length * 2).clamp(16, 256);
            palette = Uint32List(nextCap)..setRange(0, next, palette);
            _palette = palette;
          }
          palette[next] = color;
          _paletteLength = next + 1;
        } else {
          final direct = Uint32List(voxelChunkVolume);
          final indices = _indices!;
          for (var i = 0; i < direct.length; i++) {
            direct[i] = palette[indices[i]];
          }
          direct[index] = color;
          _dropPalette();
          _direct = direct;
          return true;
        }
        colorIndices[color] = next;
      }
      if (next >= uses.length) {
        uses = Uint16List((uses.length * 2).clamp(16, 256))..setAll(0, uses);
        _uses = uses;
      }
      _indices![index] = next;
      uses[next]++;
    }
    return true;
  }

  Map<int, int> _ensureColorIndices() {
    final existing = _colorIndices;
    if (existing != null) return existing;
    final map = _colorIndices = <int, int>{};
    final palette = _palette!;
    final uses = _uses!;
    for (var i = 0; i < _paletteLength; i++) {
      final c = palette[i];
      if (i == 0 || (c != 0 && uses[i] != 0)) {
        map[c] = i;
      }
    }
    return map;
  }

  void _expandUniform() {
    final color = _uniform!;
    _uniform = null;
    _indices = Uint8List(voxelChunkVolume);
    final palette = _palette = Uint32List(16);
    final uses = _uses = Uint16List(16);
    _colorIndices = null;
    if (color == 0) {
      _paletteLength = 1;
      uses[0] = voxelChunkVolume;
    } else {
      _paletteLength = 2;
      palette[1] = color;
      _indices!.fillRange(0, voxelChunkVolume, 1);
      uses[1] = voxelChunkVolume;
    }
  }

  void _promoteSparse() {
    final sparse = _sparse!;
    _sparse = null;
    final indices = _indices = Uint8List(voxelChunkVolume);
    var palette = Uint32List(16);
    var paletteLength = 1;
    final colorIndices = <int, int>{0: 0};
    for (final entry in sparse.entries) {
      final color = entry.value;
      var slot = colorIndices[color];
      if (slot == null) {
        slot = paletteLength;
        if (slot == palette.length) {
          final nextCap = (palette.length * 2).clamp(16, 256);
          palette = Uint32List(nextCap)..setRange(0, slot, palette);
        }
        palette[slot] = color;
        paletteLength++;
        colorIndices[color] = slot;
      }
      indices[entry.key] = slot;
    }
    _palette = palette;
    _paletteLength = paletteLength;
    _colorIndices = colorIndices;
    final uses = _uses = Uint16List(palette.length)..[0] = voxelChunkVolume - sparse.length;
    for (final key in sparse.keys) {
      uses[indices[key]]++;
    }
  }

  void _dropPalette() {
    _indices = null;
    _palette = null;
    _paletteLength = 0;
    _colorIndices = null;
    _uses = null;
    _freePalette.clear();
  }

  /// Bulk/idle maintenance, never a full scan on every pointer sample.
  /// Demotion uses 32 cells versus promotion at 48 to avoid representation
  /// thrashing. Direct storage returns to a palette when colors allow it.
  void compact() {
    if (count == 0) {
      _sparse = {};
      _direct = null;
      _uniform = null;
      _durability = null;
      _occupancy = null;
      _coarse4Counts = null;
      _dropPalette();
      revision++;
      return;
    }
    if (_uniform != null || _sparse != null) return;
    if (count <= 32) {
      final sparse = <int, int>{};
      for (var i = 0; i < voxelChunkVolume; i++) {
        final color = get(i);
        if (color != 0) sparse[i] = color;
      }
      _dropPalette();
      _direct = null;
      _sparse = sparse;
      revision++;
      return;
    }
    if (_direct == null) {
      final liveCount = _paletteLength - _freePalette.length;
      if (count == voxelChunkVolume && liveCount == 2) {
        final color = get(0);
        _dropPalette();
        _uniform = color;
        revision++;
      } else if (_freePalette.isNotEmpty) {
        final oldPalette = _palette!;
        final oldUses = _uses!;
        final remap = Uint8List(_paletteLength);
        final palette = Uint32List(liveCount);
        final uses = Uint16List(liveCount)..[0] = oldUses[0];
        var slot = 1;
        for (var i = 1; i < _paletteLength; i++) {
          if (oldUses[i] == 0) continue;
          remap[i] = slot;
          palette[slot] = oldPalette[i];
          uses[slot] = oldUses[i];
          slot++;
        }
        final indices = _indices!;
        for (var i = 0; i < voxelChunkVolume; i++) {
          indices[i] = remap[indices[i]];
        }
        _palette = palette;
        _paletteLength = liveCount;
        _colorIndices = null;
        _uses = uses;
        _freePalette.clear();
        revision++;
      }
      return;
    }
    final direct = _direct!;
    final paletteBuf = Uint32List(256);
    var paletteLength = 1;
    final lookup = HashMap<int, int>()..[0] = 0;
    final indices = Uint8List(voxelChunkVolume), uses = Uint16List(256);
    for (var i = 0; i < voxelChunkVolume; i++) {
      final color = direct[i];
      var slot = lookup[color];
      if (slot == null) {
        if (paletteLength == 256) return; // Still genuinely needs direct ARGB.
        slot = paletteLength;
        paletteBuf[slot] = color;
        paletteLength++;
        lookup[color] = slot;
      }
      indices[i] = slot;
      uses[slot]++;
    }
    _direct = null;
    revision++;
    if (count == voxelChunkVolume && paletteLength == 2) {
      _uniform = paletteBuf[1];
    } else {
      _palette = Uint32List(paletteLength)..setRange(0, paletteLength, paletteBuf);
      _paletteLength = paletteLength;
      _colorIndices = null;
      _indices = indices;
      _uses = uses.sublist(0, paletteLength);
    }
  }

  /// Compact native-isolate wire format: mode/aux header plus numeric payload.
  /// Mutation-only maps, reference counts and free lists never cross isolates.
  Uint8List snapshotBytes() {
    final mode = storageMode;
    final aux = switch (mode) {
      VoxelStorageMode.uniform => _uniform!,
      VoxelStorageMode.sparse => _sparse!.length,
      VoxelStorageMode.palette => _paletteLength,
      _ => 0,
    };
    final size =
        12 +
        switch (mode) {
          VoxelStorageMode.sparse => aux * 8,
          VoxelStorageMode.palette => aux * 4 + voxelChunkVolume,
          VoxelStorageMode.direct => voxelChunkVolume * 4,
          _ => 0,
        };
    final bytes = Uint8List(size), words = Uint32List.view(bytes.buffer);
    words[0] = mode.index;
    words[1] = aux;
    words[2] = count;
    switch (mode) {
      case VoxelStorageMode.sparse:
        var i = 3;
        for (final e in _sparse!.entries) {
          words[i++] = e.key;
          words[i++] = e.value;
        }
      case VoxelStorageMode.palette:
        words.setRange(3, 3 + aux, _palette!);
        bytes.setRange(12 + aux * 4, size, _indices!);
      case VoxelStorageMode.direct:
        words.setRange(3, words.length, _direct!);
      default:
        break;
    }
    return bytes;
  }

  @override
  void forEachOccupied(void Function(int index, int color) visit) {
    final sparse = _sparse;
    if (sparse != null) {
      for (final entry in sparse.entries) {
        visit(entry.key, entry.value);
      }
      return;
    }
    final uniform = _uniform;
    if (uniform != null) {
      if (uniform == 0) return;
      for (var i = 0; i < voxelChunkVolume; i++) {
        visit(i, uniform);
      }
      return;
    }
    final direct = _direct;
    if (direct != null) {
      for (var i = 0; i < voxelChunkVolume; i++) {
        final color = direct[i];
        if (color != 0) visit(i, color);
      }
      return;
    }
    final indices = _indices;
    if (indices != null) {
      final palette = _palette!;
      for (var i = 0; i < voxelChunkVolume; i++) {
        final slot = indices[i];
        if (slot != 0) visit(i, palette[slot]);
      }
    }
  }

  /// Lazily iterates over all occupied `(index, color)` pairs in this chunk.
  Iterable<({int index, int color})> get entries sync* {
    final sparse = _sparse;
    if (sparse != null) {
      for (final entry in sparse.entries) {
        yield (index: entry.key, color: entry.value);
      }
      return;
    }
    final uniform = _uniform;
    if (uniform != null) {
      if (uniform == 0) return;
      for (var i = 0; i < voxelChunkVolume; i++) {
        yield (index: i, color: uniform);
      }
      return;
    }
    final direct = _direct;
    if (direct != null) {
      for (var i = 0; i < voxelChunkVolume; i++) {
        final color = direct[i];
        if (color != 0) yield (index: i, color: color);
      }
      return;
    }
    final indices = _indices;
    if (indices != null) {
      final palette = _palette!;
      for (var i = 0; i < voxelChunkVolume; i++) {
        final slot = indices[i];
        if (slot != 0) yield (index: i, color: palette[slot]);
      }
    }
  }
}
