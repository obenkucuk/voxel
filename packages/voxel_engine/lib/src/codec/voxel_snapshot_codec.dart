import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../core/voxel_model.dart';

/// Stable, versioned disk format. Little endian independent of the host CPU.
abstract final class VoxelSnapshotCodec {
  static const _magic = 0x31584F56; // VOX1 (not a MagicaVoxel .vox file).
  static final _scratchIndices = Uint16List(voxelChunkVolume);
  static final _scratchColors = Uint32List(voxelChunkVolume);

  /// Encodes a single chunk from [source] into the VOX1 binary snapshot format.
  static Uint8List encode(VoxelChunkReader source) {
    if (source is VoxelChunk && source.count == 0) {
      final bytes = Uint8List(16);
      ByteData.sublistView(bytes).setUint32(0, _magic, Endian.little);
      return bytes;
    }
    final indices = _scratchIndices;
    final colors = _scratchColors;
    var count = 0;
    for (var i = 0; i < voxelChunkVolume; i++) {
      final color = source.get(i);
      if (color != 0) {
        indices[count] = i;
        colors[count] = color;
        count++;
      }
    }

    // Sparse path (count < 4096): uniform and paletted encodings are only valid
    // for completely occupied chunks, so skip palette/HashMap construction.
    if (count < voxelChunkVolume) {
      final bytes = Uint8List(16 + count * 6);
      final data = ByteData.sublistView(bytes);
      data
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
      final data = ByteData.sublistView(bytes);
      data
        ..setUint32(0, _magic, Endian.little)
        ..setUint32(4, 1, Endian.little)
        ..setUint32(8, voxelChunkVolume, Endian.little)
        ..setUint32(12, 1, Endian.little)
        ..setUint32(16, first, Endian.little);
      return bytes;
    }

    final palette = <int>[];
    final lookup = <int, int>{};
    for (var i = 0; i < voxelChunkVolume; i++) {
      final color = colors[i];
      if (!lookup.containsKey(color)) {
        lookup[color] = palette.length;
        palette.add(color);
        if (palette.length > 256) break;
      }
    }
    final paletted = palette.length <= 256 && 16 + palette.length * 4 + voxelChunkVolume < 16 + voxelChunkVolume * 6;
    if (paletted) {
      final bytes = Uint8List(16 + palette.length * 4 + voxelChunkVolume);
      final data = ByteData.sublistView(bytes);
      data
        ..setUint32(0, _magic, Endian.little)
        ..setUint32(4, 2, Endian.little)
        ..setUint32(8, voxelChunkVolume, Endian.little)
        ..setUint32(12, palette.length, Endian.little);
      for (var i = 0; i < palette.length; i++) {
        data.setUint32(16 + i * 4, palette[i], Endian.little);
      }
      final offset = 16 + palette.length * 4;
      for (var i = 0; i < voxelChunkVolume; i++) {
        bytes[offset + i] = lookup[colors[i]]!;
      }
      return bytes;
    }

    final bytes = Uint8List(16 + voxelChunkVolume * 6);
    final data = ByteData.sublistView(bytes);
    data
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

  /// Decodes a VOX1 binary snapshot [bytes] into a compacted [VoxelChunk].
  static VoxelChunk decode(Uint8List bytes) {
    if (bytes.length < 16) throw const FormatException('Truncated voxel chunk');
    final data = ByteData.sublistView(bytes);
    final mode = data.getUint32(4, Endian.little),
        count = data.getUint32(8, Endian.little),
        paletteSize = data.getUint32(12, Endian.little);
    if (data.getUint32(0, Endian.little) != _magic ||
        count > voxelChunkVolume ||
        mode > 2 ||
        (mode == 1 && (count != voxelChunkVolume || paletteSize != 1)) ||
        (mode == 2 && (count != voxelChunkVolume || paletteSize < 1 || paletteSize > 256)) ||
        (mode == 0 && paletteSize != 0) ||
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
    final chunk = VoxelChunk();
    if (mode == 0) {
      var previous = -1;
      for (var i = 0; i < count; i++) {
        final index = data.getUint16(16 + i * 6, Endian.little);
        if (index <= previous || index >= voxelChunkVolume) {
          throw const FormatException('Invalid voxel index');
        }
        chunk.set(index, colorAt(18 + i * 6));
        previous = index;
      }
    } else {
      final palette = [for (var i = 0; i < paletteSize; i++) colorAt(16 + i * 4)];
      for (var i = 0; i < voxelChunkVolume; i++) {
        final index = bytes[16 + paletteSize * 4 + i];
        if (index >= paletteSize) {
          throw const FormatException('Invalid palette index');
        }
        chunk.set(i, palette[index]);
      }
    }
    chunk.compact();
    return chunk;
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
