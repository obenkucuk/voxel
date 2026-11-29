import 'dart:typed_data';

import 'voxel_chunk.dart';

/// Read-only worker storage. Typed views share the transferred backing buffer;
/// no mutation maps or palette bookkeeping are retained in the worker.
final class VoxelChunkSnapshot implements VoxelChunkReader {
  VoxelChunkSnapshot._(this.byteLength);

  /// Backing snapshot payload length in bytes.
  final int byteLength;
  int _uniform = 0;
  bool _fullySolid = false;
  @override
  bool get isFullySolid => _fullySolid;
  Map<int, int>? _sparse;
  Uint8List? _indices;
  Uint32List? _palette, _direct;
  VoxelChunkOccupancy? _occupancy;
  bool _occupancyBuilt = false;

  @override
  VoxelChunkOccupancy? get occupancy {
    if (_occupancyBuilt) return _occupancy;
    _occupancyBuilt = true;
    if (_fullySolid) return null;
    final sparse = _sparse;
    final direct = _direct;
    final indices = _indices;
    if (sparse == null && direct == null && indices == null) return null;
    final cells = Uint32List(128);
    final coarse4 = Uint32List(2);
    if (sparse != null) {
      for (final i in sparse.keys) {
        cells[i >> 5] |= 1 << (i & 31);
        final b = ((i >> 10) << 4) | (((i >> 6) & 3) << 2) | ((i >> 2) & 3);
        coarse4[b >> 5] |= 1 << (b & 31);
      }
    } else if (indices != null) {
      for (var i = 0; i < voxelChunkVolume; i++) {
        if (indices[i] != 0) {
          cells[i >> 5] |= 1 << (i & 31);
          final b = ((i >> 10) << 4) | (((i >> 6) & 3) << 2) | ((i >> 2) & 3);
          coarse4[b >> 5] |= 1 << (b & 31);
        }
      }
    } else if (direct != null) {
      for (var i = 0; i < voxelChunkVolume; i++) {
        if (direct[i] != 0) {
          cells[i >> 5] |= 1 << (i & 31);
          final b = ((i >> 10) << 4) | (((i >> 6) & 3) << 2) | ((i >> 2) & 3);
          coarse4[b >> 5] |= 1 << (b & 31);
        }
      }
    }
    return _occupancy = VoxelChunkOccupancy(cells, coarse4);
  }

  /// Decodes a read-only snapshot view from wire-format [bytes] produced by [VoxelChunk.snapshotBytes].
  factory VoxelChunkSnapshot.decode(Uint8List bytes) {
    if (bytes.length < 12 || bytes.length % 4 != 0) {
      throw const FormatException('Invalid chunk snapshot size.');
    }
    final aligned = bytes.offsetInBytes % 4 == 0 ? bytes : Uint8List.fromList(bytes);
    final words = Uint32List.view(aligned.buffer, aligned.offsetInBytes, aligned.length ~/ 4);
    if (words[0] >= VoxelStorageMode.values.length) {
      throw const FormatException('Unknown chunk snapshot mode.');
    }
    final mode = VoxelStorageMode.values[words[0]], aux = words[1];
    final expected =
        12 +
        switch (mode) {
          VoxelStorageMode.sparse => aux * 8,
          VoxelStorageMode.palette => aux * 4 + voxelChunkVolume,
          VoxelStorageMode.direct => voxelChunkVolume * 4,
          _ => 0,
        };
    if (aligned.length != expected ||
        words[2] > voxelChunkVolume ||
        (mode == VoxelStorageMode.palette && (aux < 1 || aux > 256))) {
      throw const FormatException('Invalid chunk snapshot payload.');
    }
    final result = VoxelChunkSnapshot._(aligned.length).._fullySolid = words[2] == voxelChunkVolume;
    switch (mode) {
      case VoxelStorageMode.empty:
        break;
      case VoxelStorageMode.uniform:
        result._uniform = aux;
      case VoxelStorageMode.sparse:
        final sparse = <int, int>{};
        for (var i = 3; i < words.length; i += 2) {
          final index = words[i];
          if (index >= voxelChunkVolume) {
            throw const FormatException('Invalid sparse cell index.');
          }
          sparse[index] = words[i + 1];
        }
        result._sparse = sparse;
      case VoxelStorageMode.palette:
        final palette = Uint32List.sublistView(words, 3, 3 + aux);
        final indices = Uint8List.sublistView(aligned, 12 + aux * 4);
        for (var i = 0; i < indices.length; i++) {
          if (indices[i] >= aux) {
            throw const FormatException('Invalid palette index.');
          }
        }
        result._palette = palette;
        result._indices = indices;
      case VoxelStorageMode.direct:
        result._direct = Uint32List.sublistView(words, 3);
    }
    return result;
  }

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get(int index) {
    if (_sparse != null) return _sparse![index] ?? 0;
    if (_direct != null) return _direct![index];
    if (_indices != null) return _palette![_indices![index]];
    return _uniform;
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
      return;
    }
    if (_uniform != 0) {
      for (var i = 0; i < voxelChunkVolume; i++) {
        visit(i, _uniform);
      }
    }
  }
}
