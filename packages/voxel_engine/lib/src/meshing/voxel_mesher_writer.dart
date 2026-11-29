part of 'voxel_mesher.dart';

final class _MeshWriter {
  _MeshWriter(this.renderColors, {required this.kind, this._initialCapacity = 256});

  final Map<int, int> renderColors;
  final VoxelMeshKind kind;
  final int _initialCapacity;
  final parts = <VoxelMeshPart>[];
  int _capacity = 0, _count = 0;
  Float32List _records = Float32List(0);

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void _ensureCapacity() {
    if (_count == maxQuadsPerPart) _flush();
    if (_count == _capacity) {
      _capacity = _capacity == 0 ? _initialCapacity : _capacity * 2;
      if (_capacity > maxQuadsPerPart) _capacity = maxQuadsPerPart;
      _records = Float32List(_capacity * 3)..setAll(0, _records);
    }
  }

  // All mesh kinds use the same three-float record and bounded part size.
  // Write directly into the eventual output buffer instead of staging boxed
  // doubles and copying each part through an intermediate sublist.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void record(int position, int geometry, int color) {
    _ensureCapacity();
    final base = _count * 3;
    _records[base] = position.toDouble();
    _records[base + 1] = geometry.toDouble();
    _records[base + 2] = color.toDouble();
    _count++;
  }

  void append(List<VoxelMeshPart> input) {
    for (final part in input) {
      final source = part.records;
      var offset = 0;
      while (offset < source.length) {
        _ensureCapacity();
        final available = (_capacity - _count) * 3;
        final count = source.length - offset < available ? source.length - offset : available;
        _records.setRange(_count * 3, _count * 3 + count, source, offset);
        _count += count ~/ 3;
        offset += count;
      }
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void quad(int axis, int sign, int plane, int u, int v, int du, int dv, int color) {
    final face = axis * 2 + (sign > 0 ? 0 : 1);
    final position = switch (axis) {
      0 => plane | (u << 7) | (v << 14),
      1 => v | (plane << 7) | (u << 14),
      _ => u | (v << 7) | (plane << 14),
    };
    record(position | (face << 21), du | (dv << 7), (renderColors[color] ?? color) & 0xFFFFFF);
  }

  void _flush() {
    if (_count == 0) return;
    // Native transfer copies only the view, but web returns these buffers
    // directly. Compact a partial tail so small meshes do not retain the
    // writer's minimum capacity; full parts already own an exact buffer.
    final records = _count == _capacity ? _records : (Float32List(_count * 3)..setRange(0, _count * 3, _records));
    parts.add(VoxelMeshPart(records, kind: kind));
    _capacity = 0;
    _records = Float32List(0);
    _count = 0;
  }

  List<VoxelMeshPart> finish() {
    _flush();
    return parts;
  }
}
