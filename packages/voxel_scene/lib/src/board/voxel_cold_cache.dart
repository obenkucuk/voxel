import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'voxel_region_heap.dart';
import 'voxel_renderer_config.dart';

/// LRU eviction and grace-window policy for offscreen resident [VoxelRegion]s.
///
/// Only unneeded resident meshes live here; active receivers/casters cannot be
/// evicted to make room for an unrelated background region.
final class VoxelColdCache {
  VoxelColdCache({required this.config});

  final VoxelRendererConfig config;
  final LinkedHashMap<int, VoxelRegion> _cold = LinkedHashMap();
  final LinkedHashMap<int, VoxelRegion> _smallCold = LinkedHashMap();

  int _smallColdBytes = 0;
  int _evictions = 0;
  Timer? _expiry;

  int get totalRegions => _cold.length + _smallCold.length;
  int get smallRegions => _smallCold.length;
  int get smallBytes => _smallColdBytes;
  int get evictions => _evictions;

  int totalBytes() {
    var total = _smallColdBytes;
    for (final region in _cold.values) {
      total += region.bytes;
    }
    return total;
  }

  /// Removes [region] from cold tracking when it becomes needed or released.
  void remove(VoxelRegion region) {
    _cold.remove(region.packedKey);
    if (_smallCold.remove(region.packedKey) != null) {
      _smallColdBytes -= region.bytes;
    }
  }

  /// Tracks an unneeded resident [region] in the appropriate cold LRU bucket.
  void markCold(VoxelRegion region, double nowSeconds) {
    if (region.node == null || _cold.containsKey(region.packedKey) || _smallCold.containsKey(region.packedKey)) {
      return;
    }
    region.lastNeeded = nowSeconds;
    if (region.bytes < config.smallMeshBytes) {
      _smallCold[region.packedKey] = region;
      _smallColdBytes += region.bytes;
    } else {
      _cold[region.packedKey] = region;
    }
  }

  /// Evicts cold meshes exceeding small-cache limits, resident memory budget,
  /// or the grace window, and schedules the next expiry timer if needed.
  void trim({
    required double nowSeconds,
    required int Function() residentBytes,
    required void Function(VoxelRegion region) onEvict,
    required void Function() onExpiryTick,
    int extraBytes = 0,
  }) {
    final budget = config.meshBudgetBytes;
    while (_smallColdBytes > config.smallCacheBytes || _smallCold.length > config.smallCacheRegions) {
      onEvict(_smallCold.values.first);
      _evictions++;
    }
    while (residentBytes() + extraBytes > budget && (_cold.isNotEmpty || _smallCold.isNotEmpty)) {
      final oldest = _cold.isEmpty
          ? _smallCold.values.first
          : _smallCold.isEmpty
          ? _cold.values.first
          : _cold.values.first.lastNeeded <= _smallCold.values.first.lastNeeded
          ? _cold.values.first
          : _smallCold.values.first;
      onEvict(oldest);
      _evictions++;
    }
    while (_cold.isNotEmpty) {
      final region = _cold.values.first;
      if (nowSeconds - region.lastNeeded < config.coldGraceSeconds && residentBytes() + extraBytes <= budget) {
        break;
      }
      onEvict(region);
      _evictions++;
    }
    _expiry?.cancel();
    _expiry = null;
    if (_cold.isNotEmpty) {
      final remaining = config.coldGraceSeconds - (nowSeconds - _cold.values.first.lastNeeded);
      _expiry = Timer(Duration(microseconds: math.max(1, (remaining * 1e6).ceil())), onExpiryTick);
    }
  }

  void clear() {
    _expiry?.cancel();
    _expiry = null;
    _cold.clear();
    _smallCold.clear();
    _smallColdBytes = 0;
  }

  void dispose() => clear();
}
