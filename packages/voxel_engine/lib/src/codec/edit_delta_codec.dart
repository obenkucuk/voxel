import 'dart:typed_data';

import '../core/voxel_coords.dart';

/// Every dimension's edit delta: `dimension -> chunk -> (cell index -> id)`.
typedef EditsByDimension = Map<int, Map<ChunkPos, Map<int, int>>>;

/// Little-endian binary serialization for procedural world edit deltas (`magic`,
/// `version`, `seed`, and per-dimension chunk cell overrides).
class EditDeltaCodec {
  /// Creates a codec with the given format header parameters.
  const EditDeltaCodec({
    required this.magic,
    required this.version,
    required this.dimensions,
    this.legacySingleDimensionVersion,
  });

  /// Four-byte little-endian file magic identifier.
  final int magic;

  /// Current binary format version written by [encode].
  final int version;

  /// Number of dimensions encoded in each payload.
  final int dimensions;

  /// Optional legacy version number decoded as a single-dimension payload.
  final int? legacySingleDimensionVersion;

  static const int _headerBytes = 4 + 4 + 8;

  /// Serializes [edits] made against [seed] into a little-endian buffer.
  Uint8List encode(int seed, EditsByDimension edits) {
    var size = _headerBytes;
    for (var dim = 0; dim < dimensions; dim++) {
      size += 4;
      for (final e in (edits[dim] ?? const <ChunkPos, Map<int, int>>{}).values) {
        size += 8 + 8 + 4 + e.length * 5;
      }
    }
    final d = ByteData(size);
    var o = 0;
    d.setUint32(o, magic, Endian.little);
    o += 4;
    d.setUint32(o, version, Endian.little);
    o += 4;
    _setInt64LE(d, o, seed);
    o += 8;
    for (var dim = 0; dim < dimensions; dim++) {
      final all = edits[dim] ?? const <ChunkPos, Map<int, int>>{};
      d.setUint32(o, all.length, Endian.little);
      o += 4;
      for (final e in all.entries) {
        _setInt64LE(d, o, e.key.x);
        o += 8;
        _setInt64LE(d, o, e.key.z);
        o += 8;
        d.setUint32(o, e.value.length, Endian.little);
        o += 4;
        for (final b in e.value.entries) {
          d.setUint32(o, b.key, Endian.little);
          o += 4;
          d.setUint8(o, b.value);
          o += 1;
        }
      }
    }
    return d.buffer.asUint8List();
  }

  /// Decodes `(seed, edits)` from [bytes], throwing [FormatException] on invalid
  /// magic, unknown version, truncation, or trailing bytes.
  ({int seed, EditsByDimension edits}) decode(Uint8List bytes) {
    final d = ByteData.sublistView(bytes);
    var o = 0;
    void need(int n) {
      if (o + n > bytes.length) throw FormatException('edit delta cut short', bytes, o);
    }

    need(_headerBytes);
    if (d.getUint32(o, Endian.little) != magic) {
      throw FormatException('not an edit delta: wrong magic', bytes, o);
    }
    o += 4;
    final fileVersion = d.getUint32(o, Endian.little);
    final legacy = legacySingleDimensionVersion != null && fileVersion == legacySingleDimensionVersion;
    if (fileVersion != version && !legacy) {
      throw FormatException('unknown edit delta version $fileVersion', bytes, o);
    }
    o += 4;
    final seed = _getInt64LE(d, o);
    o += 8;
    final edits = <int, Map<ChunkPos, Map<int, int>>>{};
    for (var dim = 0; dim < (legacy ? 1 : dimensions); dim++) {
      final all = <ChunkPos, Map<int, int>>{};
      need(4);
      final n = d.getUint32(o, Endian.little);
      o += 4;
      for (var c = 0; c < n; c++) {
        need(8 + 8 + 4);
        final cx = _getInt64LE(d, o);
        o += 8;
        final cz = _getInt64LE(d, o);
        o += 8;
        final count = d.getUint32(o, Endian.little);
        o += 4;
        need(count * 5);
        final cells = <int, int>{};
        for (var e = 0; e < count; e++) {
          final i = d.getUint32(o, Endian.little);
          o += 4;
          cells[i] = d.getUint8(o);
          o += 1;
        }
        all[(x: cx, z: cz)] = cells;
      }
      edits[dim] = all;
    }
    if (o != bytes.length) {
      throw FormatException('${bytes.length - o} bytes after the edit delta', bytes, o);
    }
    return (seed: seed, edits: edits);
  }

  static void _setInt64LE(ByteData d, int offset, int value) {
    final lo = value & 0xFFFFFFFF;
    final hi = (value - lo) ~/ 0x100000000;
    d.setUint32(offset, lo, Endian.little);
    d.setInt32(offset + 4, hi, Endian.little);
  }

  static int _getInt64LE(ByteData d, int offset) {
    final lo = d.getUint32(offset, Endian.little);
    final hi = d.getInt32(offset + 4, Endian.little);
    return hi * 0x100000000 + lo;
  }
}
