import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

/// Retained 32³ render region state tracked by `VoxelRenderer`.
final class VoxelRegion {
  VoxelRegion(this.key) : packedKey = PackedChunkKey.fromKey(key).raw;

  final ChunkKey key;
  final int packedKey;
  final center = vm.Vector3.zero();
  final half = vm.Vector3.zero();
  final boundCenter = vm.Vector3.zero();

  int step = 1, renderedStep = 0, revision = 0, bytes = 0, heapIndex = -1;
  int inFlightStep = 0;
  int lastDispatchedMicros = 0;
  int faces = 0, triangles = 0;
  bool dirty = true, inFlight = false, needed = false, visible = false;
  double priority = 0, lastNeeded = 0;
  Node? node;
}

/// Staged mesh upload sliced across frame budgets.
final class VoxelUpload {
  VoxelUpload(this.region, this.revision, this.step, this.parts, this.bytes, this.queuedAt);

  final int queuedAt;
  int lastYield = 0;
  bool started = false;
  final VoxelRegion region;
  final int revision, step, bytes;
  final List<VoxelMeshPart> parts;
  final node = Node();
  int nextPart = 0;
  int uploadedBytes = 0;
}

/// Indexed binary min-heap: O(log R) enqueue/update/pop, O(R) heapify.
/// One queue entry per region prevents stale edit requests growing unbounded.
final class VoxelRegionHeap {
  final List<VoxelRegion> _items = [];

  bool get isEmpty => _items.isEmpty;

  void clear() {
    for (final region in _items) {
      region.heapIndex = -1;
    }
    _items.clear();
  }

  void rebuild(Iterable<VoxelRegion> regions) {
    clear();
    for (final region in regions) {
      region.heapIndex = _items.length;
      _items.add(region);
    }
    for (var i = _items.length ~/ 2 - 1; i >= 0; i--) {
      _down(i);
    }
  }

  void put(VoxelRegion region) {
    if (region.inFlight) return;
    if (region.heapIndex < 0) {
      region.heapIndex = _items.length;
      _items.add(region);
    }
    _up(region.heapIndex);
    _down(region.heapIndex);
  }

  VoxelRegion? pop() {
    if (_items.isEmpty) return null;
    final region = _items.first;
    remove(region);
    return region;
  }

  void remove(VoxelRegion region) {
    final index = region.heapIndex;
    if (index < 0) return;
    final last = _items.removeLast();
    region.heapIndex = -1;
    if (index == _items.length) return;
    _items[index] = last;
    last.heapIndex = index;
    _up(last.heapIndex);
    _down(last.heapIndex);
  }

  void _swap(int a, int b) {
    final item = _items[a];
    _items[a] = _items[b];
    _items[b] = item;
    _items[a].heapIndex = a;
    _items[b].heapIndex = b;
  }

  void _up(int i) {
    while (i > 0) {
      final parent = (i - 1) ~/ 2;
      if (_items[parent].priority <= _items[i].priority) break;
      _swap(parent, i);
      i = parent;
    }
  }

  void _down(int i) {
    while (i * 2 + 1 < _items.length) {
      var child = i * 2 + 1;
      if (child + 1 < _items.length && _items[child + 1].priority < _items[child].priority) {
        child++;
      }
      if (_items[i].priority <= _items[child].priority) break;
      _swap(i, child);
      i = child;
    }
  }
}
