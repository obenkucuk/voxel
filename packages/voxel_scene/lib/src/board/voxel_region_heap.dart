import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

/// Retained 32³ render region state tracked by `VoxelRenderer`.
final class VoxelRegion {
  /// Creates render state for the region identified by [key].
  VoxelRegion(this.key) : packedKey = PackedChunkKey.fromKey(key).raw;

  /// The chunk-space coordinates of this region.
  final ChunkKey key;

  /// The packed integer representation of [key].
  final int packedKey;

  /// The world-space center of the region's voxel bounds.
  final center = vm.Vector3.zero();

  /// The world-space half-extents of the region's voxel bounds.
  final half = vm.Vector3.zero();

  /// The world-space center of the region's bounding sphere.
  final boundCenter = vm.Vector3.zero();

  /// The target LOD step for this region.
  int step = 1;

  /// The currently rendered LOD step, or `0` if not resident.
  int renderedStep = 0;

  /// Monotonically incremented revision number for invalidating stale jobs.
  int revision = 0;

  /// The revision of the currently resident mesh, or `-1` if not resident.
  int renderedRevision = -1;

  /// Incremented on format- or layout-breaking invalidations (reset, resize,
  /// topology change, LOD step change) that must never commit stale results.
  int formatEpoch = 0;

  /// Consecutive edit-only stale discards for this region; enables forward
  /// progress under sustained rapid edits once a region has already discarded.
  int consecutiveDiscards = 0;

  /// The GPU memory footprint of the currently resident mesh, in bytes.
  int bytes = 0;

  /// The current index of this region in [VoxelRegionHeap], or `-1` if absent.
  int heapIndex = -1;

  /// The LOD step of the currently in-flight mesh job, or `0` if idle.
  int inFlightStep = 0;

  /// Timestamp in microseconds when a mesh job was last dispatched for this region.
  int lastDispatchedMicros = 0;

  /// The number of faces in the currently resident mesh.
  int faces = 0;

  /// The number of triangles in the currently resident mesh.
  int triangles = 0;

  /// Whether this region needs to be remeshed.
  bool dirty = true;

  /// Whether a worker mesh job or staged upload is currently in flight.
  bool inFlight = false;

  /// Whether this region is currently needed for visibility or shadow casting.
  bool needed = false;

  /// Whether this region is currently inside the camera frustum.
  bool visible = false;

  /// Scheduling priority in [VoxelRegionHeap]; lower values are processed first.
  double priority = 0;

  /// Timestamp in seconds when this region was last marked as needed.
  double lastNeeded = 0;

  /// The scene graph node holding the resident mesh, or `null` if not resident.
  Node? node;
}

/// Staged mesh upload sliced across frame budgets.
final class VoxelUpload {
  /// Creates a staged upload for [region] at [revision], LOD [step], and [formatEpoch].
  VoxelUpload(this.region, this.revision, this.step, this.parts, this.bytes, this.queuedAt, {this.formatEpoch = 0});

  /// Timestamp in microseconds when this upload was enqueued.
  final int queuedAt;

  /// Timestamp in microseconds when this upload last yielded its frame budget.
  int lastYield = 0;

  /// Whether GPU upload work has started for this staged upload.
  bool started = false;

  /// The target region that owns this upload.
  final VoxelRegion region;

  /// The region revision captured when this mesh job was dispatched.
  final int revision;

  /// The region format epoch captured when this mesh job was dispatched.
  final int formatEpoch;

  /// The LOD step built for this upload.
  final int step;

  /// The total estimated GPU memory footprint of [parts], in bytes.
  final int bytes;

  /// The mesh parts to upload into [node].
  final List<VoxelMeshPart> parts;

  /// The staging scene node accumulating uploaded mesh parts.
  final node = Node();

  /// The index of the next mesh part in [parts] to upload.
  int nextPart = 0;

  /// The cumulative GPU bytes uploaded so far for this staged upload.
  int uploadedBytes = 0;
}

/// Indexed binary min-heap: O(log R) enqueue/update/pop, O(R) heapify.
/// One queue entry per region prevents stale edit requests growing unbounded.
final class VoxelRegionHeap {
  final List<VoxelRegion> _items = [];

  /// Whether the heap contains no regions.
  bool get isEmpty => _items.isEmpty;

  /// Removes all regions from the heap and resets their indices.
  void clear() {
    for (final region in _items) {
      region.heapIndex = -1;
    }
    _items.clear();
  }

  /// Replaces the heap contents with [regions] in O(R) time.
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

  /// Inserts [region] or updates its position if already present.
  void put(VoxelRegion region) {
    if (region.inFlight) return;
    if (region.heapIndex < 0) {
      region.heapIndex = _items.length;
      _items.add(region);
    }
    _up(region.heapIndex);
    _down(region.heapIndex);
  }

  /// Removes and returns the lowest-priority region, or `null` if empty.
  VoxelRegion? pop() {
    if (_items.isEmpty) return null;
    final region = _items.first;
    remove(region);
    return region;
  }

  /// Removes [region] from the heap if present.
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
