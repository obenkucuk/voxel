import 'dart:collection';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../core/voxel_chunk.dart';
import '../core/voxel_model.dart';

/// Stable, versioned disk format. Little endian independent of the host CPU.
abstract final class VoxelSnapshotCodec {
  static const _magic = 0x31584F56; // VOX1 (not a MagicaVoxel .vox file).
  static final _scratchIndices = Uint16List(voxelChunkVolume);
  static final _scratchColors = Uint32List(voxelChunkVolume);
  static final _scratchPaletteIndices = Uint8List(voxelChunkVolume);

  /// Encodes a single chunk from [source] into the VOX1 binary snapshot format.
  static Uint8List encode(VoxelChunkReader source) {
    final indices = _scratchIndices;
    final colors = _scratchColors;
    if (source is VoxelChunk) {
      final count = source.count;
      if (count == 0) {
        final bytes = Uint8List(16);
        ByteData.sublistView(bytes).setUint32(0, _magic, Endian.little);
        return bytes;
      }
      final mode = source.storageMode;
      if (mode == VoxelStorageMode.uniform) {
        final bytes = Uint8List(20);
        ByteData.sublistView(bytes)
          ..setUint32(0, _magic, Endian.little)
          ..setUint32(4, 1, Endian.little)
          ..setUint32(8, voxelChunkVolume, Endian.little)
          ..setUint32(12, 1, Endian.little)
          ..setUint32(16, source.get(0), Endian.little);
        return bytes;
      }
      if (mode == VoxelStorageMode.sparse) {
        var n = 0;
        source.forEachOccupied((index, color) {
          var j = n;
          while (j > 0 && indices[j - 1] > index) {
            indices[j] = indices[j - 1];
            colors[j] = colors[j - 1];
            j--;
          }
          indices[j] = index;
          colors[j] = color;
          n++;
        });
        return _encodeSparse(indices, colors, n);
      }
    }

    var count = 0;
    for (var i = 0; i < voxelChunkVolume; i++) {
      final color = source.get(i);
      if (color != 0) {
        indices[count] = i;
        colors[count] = color;
        count++;
      }
    }

    if (count == 0) {
      final bytes = Uint8List(16);
      ByteData.sublistView(bytes).setUint32(0, _magic, Endian.little);
      return bytes;
    }

    // Partial chunk (0 < count < 4096): try mode 3 (partial paletted) when it
    // can beat sparse encoding (16 + count * 6), otherwise emit mode 0.
    if (count < voxelChunkVolume) {
      if (16 + 2 * 4 + voxelChunkVolume < 16 + count * 6) {
        final palette = <int>[0];
        final lookup = HashMap<int, int>();
        final paletteIndices = _scratchPaletteIndices..fillRange(0, voxelChunkVolume, 0);
        for (var i = 0; i < count; i++) {
          final color = colors[i];
          var slot = lookup[color];
          if (slot == null) {
            if (palette.length == 256) {
              palette.add(color);
              break;
            }
            slot = palette.length;
            palette.add(color);
            lookup[color] = slot;
          }
          paletteIndices[indices[i]] = slot;
        }
        if (palette.length <= 256 && 16 + palette.length * 4 + voxelChunkVolume < 16 + count * 6) {
          final headerAndPalette = 16 + palette.length * 4;
          final bytes = Uint8List(headerAndPalette + voxelChunkVolume);
          final data = ByteData.sublistView(bytes)
            ..setUint32(0, _magic, Endian.little)
            ..setUint32(4, 3, Endian.little)
            ..setUint32(8, count, Endian.little)
            ..setUint32(12, palette.length, Endian.little);
          for (var i = 0; i < palette.length; i++) {
            data.setUint32(16 + i * 4, palette[i], Endian.little);
          }
          bytes.setRange(headerAndPalette, bytes.length, paletteIndices);
          return bytes;
        }
      }
      return _encodeSparse(indices, colors, count);
    }

    // Full chunk (count == voxelChunkVolume): check uniform first, then palette.
    final first = colors[0];
    var uniform = true;
    for (var i = 1; i < voxelChunkVolume; i++) {
      if (colors[i] != first) {
        uniform = false;
        break;
      }
    }
    if (uniform) {
      final bytes = Uint8List(20);
      ByteData.sublistView(bytes)
        ..setUint32(0, _magic, Endian.little)
        ..setUint32(4, 1, Endian.little)
        ..setUint32(8, voxelChunkVolume, Endian.little)
        ..setUint32(12, 1, Endian.little)
        ..setUint32(16, first, Endian.little);
      return bytes;
    }

    final palette = <int>[];
    final lookup = HashMap<int, int>();
    final paletteIndices = _scratchPaletteIndices;
    for (var i = 0; i < voxelChunkVolume; i++) {
      final color = colors[i];
      var slot = lookup[color];
      if (slot == null) {
        if (palette.length == 256) {
          palette.add(color);
          break;
        }
        slot = palette.length;
        palette.add(color);
        lookup[color] = slot;
      }
      paletteIndices[i] = slot;
    }
    final paletted = palette.length <= 256 && 16 + palette.length * 4 + voxelChunkVolume < 16 + voxelChunkVolume * 6;
    if (paletted) {
      final headerAndPalette = 16 + palette.length * 4;
      final bytes = Uint8List(headerAndPalette + voxelChunkVolume);
      final data = ByteData.sublistView(bytes)
        ..setUint32(0, _magic, Endian.little)
        ..setUint32(4, 2, Endian.little)
        ..setUint32(8, voxelChunkVolume, Endian.little)
        ..setUint32(12, palette.length, Endian.little);
      for (var i = 0; i < palette.length; i++) {
        data.setUint32(16 + i * 4, palette[i], Endian.little);
      }
      bytes.setRange(headerAndPalette, bytes.length, paletteIndices);
      return bytes;
    }

    final bytes = Uint8List(16 + voxelChunkVolume * 6);
    final data = ByteData.sublistView(bytes)
      ..setUint32(0, _magic, Endian.little)
      ..setUint32(4, 0, Endian.little)
      ..setUint32(8, voxelChunkVolume, Endian.little)
      ..setUint32(12, 0, Endian.little);
    for (var i = 0; i < voxelChunkVolume; i++) {
      data.setUint16(16 + i * 6, i, Endian.little);
      data.setUint32(18 + i * 6, colors[i], Endian.little);
    }
    return bytes;
  }

  static Uint8List _encodeSparse(Uint16List indices, Uint32List colors, int count) {
    final bytes = Uint8List(16 + count * 6);
    final data = ByteData.sublistView(bytes)
      ..setUint32(0, _magic, Endian.little)
      ..setUint32(4, 0, Endian.little)
      ..setUint32(8, count, Endian.little)
      ..setUint32(12, 0, Endian.little);
    for (var i = 0; i < count; i++) {
      data.setUint16(16 + i * 6, indices[i], Endian.little);
      data.setUint32(18 + i * 6, colors[i], Endian.little);
    }
    return bytes;
  }

  /// Decodes a VOX1 binary snapshot [bytes] into a compacted [VoxelChunk].
  static VoxelChunk decode(Uint8List bytes) {
    if (bytes.length < 16) throw const FormatException('Truncated voxel chunk');
    final data = ByteData.sublistView(bytes);
    final mode = data.getUint32(4, Endian.little);
    final count = data.getUint32(8, Endian.little);
    final paletteSize = data.getUint32(12, Endian.little);
    if (data.getUint32(0, Endian.little) != _magic ||
        count > voxelChunkVolume ||
        mode > 3 ||
        (mode == 0 && paletteSize != 0) ||
        (mode == 1 && (count != voxelChunkVolume || paletteSize != 1)) ||
        (mode == 2 && (count != voxelChunkVolume || paletteSize < 1 || paletteSize > 256)) ||
        (mode == 3 && (count == 0 || count >= voxelChunkVolume || paletteSize < 2 || paletteSize > 256)) ||
        bytes.length !=
            (mode == 0
                ? 16 + count * 6
                : mode == 1
                ? 20
                : 16 + paletteSize * 4 + voxelChunkVolume)) {
      throw const FormatException('Invalid voxel chunk');
    }
    int colorAt(int offset) {
      final color = data.getUint32(offset, Endian.little);
      if (color >>> 24 != 255) {
        throw const FormatException('Invalid voxel color');
      }
      return color;
    }

    if (mode == 1) return VoxelChunk.uniform(colorAt(16));
    if (mode == 0) {
      final chunk = VoxelChunk();
      var previous = -1;
      for (var i = 0; i < count; i++) {
        final index = data.getUint16(16 + i * 6, Endian.little);
        if (index <= previous || index >= voxelChunkVolume) {
          throw const FormatException('Invalid voxel index');
        }
        chunk.set(index, colorAt(18 + i * 6));
        previous = index;
      }
      if (count > 48) chunk.compact();
      return chunk;
    }

    final dataOffset = 16 + paletteSize * 4;
    if (mode == 2) {
      if (paletteSize == 1) {
        final color0 = colorAt(16);
        for (var i = 0; i < voxelChunkVolume; i++) {
          if (bytes[dataOffset + i] != 0) {
            throw const FormatException('Invalid palette index');
          }
        }
        return VoxelChunk.uniform(color0);
      }
      if (paletteSize == 256) {
        final colors = Uint32List(256);
        final seen = HashSet<int>();
        var hasDup = false;
        for (var i = 0; i < 256; i++) {
          final color = colorAt(16 + i * 4);
          colors[i] = color;
          if (!seen.add(color)) hasDup = true;
        }
        final direct = Uint32List(voxelChunkVolume);
        for (var i = 0; i < voxelChunkVolume; i++) {
          direct[i] = colors[bytes[dataOffset + i]];
        }
        final chunk = VoxelChunk.fromDirect(direct, count: voxelChunkVolume);
        if (hasDup) chunk.compact();
        return chunk;
      }
      final chunkPalette = Uint32List(paletteSize + 1);
      final seen = paletteSize > 16 ? HashSet<int>() : null;
      var hasDup = false;
      for (var i = 0; i < paletteSize; i++) {
        final color = colorAt(16 + i * 4);
        if (seen != null) {
          if (!seen.add(color)) hasDup = true;
        } else {
          for (var j = 1; j <= i; j++) {
            if (chunkPalette[j] == color) {
              hasDup = true;
              break;
            }
          }
        }
        chunkPalette[i + 1] = color;
      }
      final indices = Uint8List(voxelChunkVolume);
      final uses = Uint16List(paletteSize + 1);
      for (var i = 0; i < voxelChunkVolume; i++) {
        final idx = bytes[dataOffset + i];
        if (idx >= paletteSize) {
          throw const FormatException('Invalid palette index');
        }
        final mapped = idx + 1;
        indices[i] = mapped;
        uses[mapped]++;
      }
      var hasUnused = false;
      for (var i = 1; i <= paletteSize; i++) {
        if (uses[i] == 0) {
          hasUnused = true;
          break;
        }
      }
      if (!hasDup && !hasUnused) {
        return VoxelChunk.fromRawPalette(palette: chunkPalette, indices: indices, uses: uses, count: voxelChunkVolume);
      }
      final chunk = VoxelChunk();
      for (var i = 0; i < voxelChunkVolume; i++) {
        chunk.set(i, chunkPalette[indices[i]]);
      }
      chunk.compact();
      return chunk;
    }

    // mode == 3: partial paletted chunk (0 < count < 4096, palette[0] == 0).
    if (data.getUint32(16, Endian.little) != 0) {
      throw const FormatException('Invalid voxel color');
    }
    final palette = Uint32List(paletteSize);
    final seen = paletteSize > 16 ? HashSet<int>() : null;
    for (var i = 1; i < paletteSize; i++) {
      final color = colorAt(16 + i * 4);
      if (seen != null) {
        if (!seen.add(color)) throw const FormatException('Invalid voxel color');
      } else {
        for (var j = 1; j < i; j++) {
          if (palette[j] == color) throw const FormatException('Invalid voxel color');
        }
      }
      palette[i] = color;
    }
    final indices = Uint8List(voxelChunkVolume);
    final uses = Uint16List(paletteSize);
    for (var i = 0; i < voxelChunkVolume; i++) {
      final idx = bytes[dataOffset + i];
      if (idx >= paletteSize) {
        throw const FormatException('Invalid palette index');
      }
      indices[i] = idx;
      uses[idx]++;
    }
    if (voxelChunkVolume - uses[0] != count) {
      throw const FormatException('Invalid voxel chunk');
    }
    if (count <= 32) {
      final chunk = VoxelChunk();
      for (var i = 0; i < voxelChunkVolume; i++) {
        final idx = indices[i];
        if (idx != 0) chunk.set(i, palette[idx]);
      }
      return chunk;
    }
    return VoxelChunk.fromRawPalette(palette: palette, indices: indices, uses: uses, count: count);
  }

  /// Computes a deterministic SHA-256 hex digest of [model]'s dimensions, chunks, and durability overrides.
  static String fingerprint(VoxelModel model) {
    final digest = _DigestSink();
    final sink = sha256.startChunkedConversion(digest);
    final header = ByteData(12)
      ..setUint32(0, model.width, Endian.little)
      ..setUint32(4, model.height, Endian.little)
      ..setUint32(8, model.depth, Endian.little);
    sink.add(header.buffer.asUint8List());
    final keys = model.chunkKeys.toList()
      ..sort((a, b) {
        final x = a.x.compareTo(b.x);
        if (x != 0) return x;
        final y = a.y.compareTo(b.y);
        return y != 0 ? y : a.z.compareTo(b.z);
      });
    if (keys.isNotEmpty) {
      final chunkBytes = Uint8List(12 + voxelChunkVolume * 4);
      final buffer = ByteData.sublistView(chunkBytes);
      for (final key in keys) {
        final source = model.chunkReader(key)!;
        buffer
          ..setUint32(0, key.x, Endian.little)
          ..setUint32(4, key.y, Endian.little)
          ..setUint32(8, key.z, Endian.little);
        for (var i = 0; i < voxelChunkVolume; i++) {
          buffer.setUint32(12 + i * 4, source.get(i), Endian.little);
        }
        sink.add(chunkBytes);
      }
    }
    final durability = model.durabilityOverrides.entries.toList()
      ..sort((a, b) {
        final x = a.key.x.compareTo(b.key.x);
        if (x != 0) return x;
        final y = a.key.y.compareTo(b.key.y);
        return y != 0 ? y : a.key.z.compareTo(b.key.z);
      });
    // Omit this extension for ordinary models to retain legacy fingerprints.
    if (durability.isNotEmpty) {
      final durHeader = ByteData(8)
        ..setUint32(0, 0x31525544, Endian.little) // DUR1.
        ..setUint32(4, durability.length, Endian.little);
      sink.add(durHeader.buffer.asUint8List());
      final recordBytes = Uint8List(16);
      final record = ByteData.sublistView(recordBytes);
      for (final entry in durability) {
        final cell = entry.key;
        record
          ..setUint32(0, cell.x, Endian.little)
          ..setUint32(4, cell.y, Endian.little)
          ..setUint32(8, cell.z, Endian.little)
          ..setUint32(12, entry.value, Endian.little);
        sink.add(recordBytes);
      }
    }
    sink.close();
    return digest.value.toString();
  }
}

final class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}
