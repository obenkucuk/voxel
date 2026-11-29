import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../core/voxel_model.dart';

/// Decoded compiled voxel asset containing the [VoxelModel], source digest, and optional metadata.
typedef DecodedCompiledVoxel = ({VoxelModel model, String sourceSha256, Uint8List? metadata});

/// VXC1 v2/v3: fixed little-endian fields, source SHA-256, ordered chunks, and
/// optional trailing metadata payload (v3).
/// An offline derivative of a fresh VOX import, separate from saved games.
abstract final class VoxelCompiledCodec {
  static const _magic = 0x31435856;
  static const _versionV2 = 2;
  static const _versionV3 = 3;
  static const _v2HeaderSize = 68;
  static const _v3HeaderSize = 72;

  /// Encodes [model] in [insertionOrder] with [sourceSha256] and optional [metadata].
  static Uint8List encode(
    VoxelModel model, {
    required List<ChunkKey> insertionOrder,
    required String sourceSha256,
    Uint8List? metadata,
  }) {
    final digest = _digest(sourceSha256);
    if (insertionOrder.length != model.chunkCount ||
        insertionOrder.toSet().length != model.chunkCount ||
        model.durabilityOverrides.isNotEmpty ||
        model.durabilityRevision < model.blockCount) {
      throw ArgumentError('Compiled assets require a fresh VOX import.');
    }
    final hasMetadata = metadata != null;
    final version = hasMetadata ? _versionV3 : _versionV2;
    final headerSize = hasMetadata ? _v3HeaderSize : _v2HeaderSize;
    final header = ByteData(headerSize);
    final fields = [
      _magic,
      version,
      model.width,
      model.height,
      model.depth,
      model.blockCount,
      model.revision,
      model.durabilityRevision,
      model.chunkCount,
    ];
    for (var i = 0; i < fields.length; i++) {
      if (fields[i] < 0 || fields[i] > 0xffffffff) {
        throw ArgumentError('u32 overflow');
      }
      header.setUint32(i * 4, fields[i], Endian.little);
    }
    header.buffer.asUint8List().setRange(36, _v2HeaderSize, digest);
    if (hasMetadata) {
      if (metadata.length > 0xffffffff) {
        throw ArgumentError('metadata u32 overflow');
      }
      header.setUint32(_v2HeaderSize, metadata.length, Endian.little);
    }
    final out = BytesBuilder(copy: false)..add(header.buffer.asUint8List());
    for (final key in insertionOrder) {
      final chunk = model.chunkReader(key);
      if (chunk is! VoxelChunk) {
        throw ArgumentError('Missing compiled source chunk');
      }
      final payload = chunk.compiledBytes(), record = ByteData(20);
      final fields = [key.x, key.y, key.z, chunk.revision, payload.length];
      for (var i = 0; i < fields.length; i++) {
        record.setUint32(i * 4, fields[i], Endian.little);
      }
      out.add(record.buffer.asUint8List());
      out.add(payload);
    }
    if (hasMetadata && metadata.isNotEmpty) {
      out.add(metadata);
    }
    return out.takeBytes();
  }

  /// Decodes a gzip-compressed compiled asset into a [VoxelModel].
  static VoxelModel decodeGzip(Uint8List bytes, {String? expectedSourceSha256}) =>
      decodeGzipWithMetadata(bytes, expectedSourceSha256: expectedSourceSha256).model;

  /// Decodes an uncompressed compiled asset into a [VoxelModel].
  static VoxelModel decode(Uint8List bytes, {String? expectedSourceSha256}) =>
      decodeWithMetadata(bytes, expectedSourceSha256: expectedSourceSha256).model;

  /// Decodes a gzip-compressed compiled asset along with its source digest and metadata.
  static DecodedCompiledVoxel decodeGzipWithMetadata(Uint8List bytes, {String? expectedSourceSha256}) =>
      decodeWithMetadata(
        const GZipDecoder().decodeBytes(bytes, verify: true, throwOnError: true),
        expectedSourceSha256: expectedSourceSha256,
      );

  /// Decodes an uncompressed compiled asset along with its source digest and metadata.
  static DecodedCompiledVoxel decodeWithMetadata(Uint8List bytes, {String? expectedSourceSha256}) {
    if (bytes.length < _v2HeaderSize) {
      throw const FormatException('Short compiled asset');
    }
    final data = ByteData.sublistView(bytes);
    int word(int offset) => data.getUint32(offset, Endian.little);
    final magic = word(0);
    final version = word(4);
    if (magic != _magic || (version != _versionV2 && version != _versionV3)) {
      throw const FormatException('Invalid compiled header');
    }
    final headerSize = version == _versionV3 ? _v3HeaderSize : _v2HeaderSize;
    if (bytes.length < headerSize) {
      throw const FormatException('Short compiled asset');
    }
    final width = word(8), height = word(12), depth = word(16), count = word(20);
    final revision = word(24), durability = word(28), chunks = word(32);
    final metadataLength = version == _versionV3 ? word(_v2HeaderSize) : 0;
    if (expectedSourceSha256 != null) {
      final digest = _digest(expectedSourceSha256);
      for (var i = 0; i < digest.length; i++) {
        if (bytes[36 + i] != digest[i]) {
          throw const FormatException('Stale compiled asset');
        }
      }
    }
    final availableForChunks = bytes.length - headerSize - metadataLength;
    if (availableForChunks < 0 ||
        width == 0 ||
        height == 0 ||
        depth == 0 ||
        chunks > availableForChunks ~/ 32 ||
        // Empty normal boards are valid for levels made entirely of objects.
        // They have no chunks or revision history in a fresh compiled asset.
        (chunks == 0 && (count != 0 || revision != 0 || durability != 0)) ||
        (chunks != 0 && count == 0) ||
        durability < count ||
        revision < count) {
      throw const FormatException('Invalid compiled header');
    }
    final chunkEnd = bytes.length - metadataLength;
    var parsedEnd = headerSize;
    Iterable<({ChunkKey key, int revision, Uint8List bytes})> records() sync* {
      var offset = headerSize;
      for (var i = 0; i < chunks; i++) {
        if (offset + 20 > chunkEnd) {
          throw const FormatException('Short compiled record');
        }
        final key = (x: word(offset), y: word(offset + 4), z: word(offset + 8));
        final revision = word(offset + 12), length = word(offset + 16);
        offset += 20;
        if (length < 12 || length > chunkEnd - offset) {
          throw const FormatException('Invalid compiled chunk length');
        }
        yield (key: key, revision: revision, bytes: Uint8List.sublistView(bytes, offset, offset + length));
        offset += length;
      }
      if (offset != chunkEnd) {
        throw const FormatException('Trailing compiled bytes');
      }
      parsedEnd = offset;
    }

    final model = VoxelModel.fromCompiledChunks(
      width: width,
      height: height,
      depth: depth,
      revision: revision,
      durabilityRevision: durability,
      chunks: records(),
    );
    if (model.blockCount != count) {
      throw const FormatException('Invalid compiled block count');
    }
    final metadata = version == _versionV3
        ? Uint8List.fromList(Uint8List.sublistView(bytes, parsedEnd, parsedEnd + metadataLength))
        : null;
    final sourceSha256 = expectedSourceSha256 ?? _hexDigest(bytes, 36, 32);
    return (model: model, sourceSha256: sourceSha256, metadata: metadata);
  }

  static String _hexDigest(Uint8List bytes, int start, int length) {
    final buffer = StringBuffer();
    for (var i = start; i < start + length; i++) {
      buffer.write(bytes[i].toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  static Uint8List _digest(String value) {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(value)) {
      throw ArgumentError('Expected source SHA-256');
    }
    return Uint8List.fromList([for (var i = 0; i < 64; i += 2) int.parse(value.substring(i, i + 2), radix: 16)]);
  }
}
