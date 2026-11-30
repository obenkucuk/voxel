import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

import '../shape/voxel_analytical_shape.dart';

/// Segment parameter `t` of the first [box] surface; direction need not be normalized.
double? slabRayEntry(vm.Aabb3 box, vm.Vector3 origin, vm.Vector3 direction) {
  final min = box.min, max = box.max;
  var near = 0.0, far = double.infinity;
  for (var axis = 0; axis < 3; axis++) {
    final d = direction[axis];
    if (d.abs() < 1e-10) {
      if (origin[axis] < min[axis] || origin[axis] > max[axis]) {
        return null;
      }
      continue;
    }
    final a = (min[axis] - origin[axis]) / d;
    final b = (max[axis] - origin[axis]) / d;
    near = math.max(near, math.min(a, b));
    far = math.min(far, math.max(a, b));
    if (near > far) return null;
  }
  return far < 0 ? null : near;
}

/// Flat-array longest-axis BVH for analytical obstacle occlusion queries.
///
/// Uses contiguous `Float64List` bounds and `Int32List` node topology instead
/// of heap-allocated recursive branch/vector objects, eliminating pointer chasing.
final class VoxelShapeBvh {
  /// Builds a BVH over raw axis-aligned [boxes].
  factory VoxelShapeBvh.boxes(List<vm.Aabb3> boxes) => VoxelShapeBvh._build(boxes, null);

  /// Builds a BVH over analytical shapes for exact bevel/compound obstruction.
  factory VoxelShapeBvh.shapes(List<VoxelAnalyticalShape> shapes) =>
      VoxelShapeBvh._build([for (final s in shapes) s.bounds], List.unmodifiable(shapes));

  factory VoxelShapeBvh._build(List<vm.Aabb3> boxes, List<VoxelAnalyticalShape>? shapes) {
    final n = boxes.length;
    if (n == 0) {
      return VoxelShapeBvh._(0, Float64List(0), Int32List(0), Int32List(0), const []);
    }
    final order = Int32List(n);
    final itemBounds = Float64List(n * 6);
    for (var i = 0; i < n; i++) {
      order[i] = i;
      final b = boxes[i];
      final base = i * 6;
      itemBounds[base] = b.min.x;
      itemBounds[base + 1] = b.min.y;
      itemBounds[base + 2] = b.min.z;
      itemBounds[base + 3] = b.max.x;
      itemBounds[base + 4] = b.max.y;
      itemBounds[base + 5] = b.max.z;
    }

    final nodeCount = 2 * n - 1;
    final bounds = Float64List(nodeCount * 6);
    final left = Int32List(nodeCount);
    final right = Int32List(nodeCount);
    var nextNode = 0;

    // Reusable 8-bin SAH scratch (allocated once per BVH build for large scenes).
    const sahBins = 8;
    final binCounts = n > 16 ? Int32List(sahBins) : null;
    final binBounds = n > 16 ? Float64List(sahBins * 6) : null;
    final leftArea = n > 16 ? Float64List(sahBins - 1) : null;
    final leftCounts = n > 16 ? Int32List(sahBins - 1) : null;

    double halfArea(double x0, double y0, double z0, double x1, double y1, double z1) {
      final ex = x1 - x0, ey = y1 - y0, ez = z1 - z0;
      return ex * ey + ey * ez + ez * ex;
    }

    int buildRange(int start, int end) {
      final node = nextNode++;
      final bBase = node * 6;
      if (end - start == 1) {
        final item = order[start];
        final iBase = item * 6;
        bounds[bBase] = itemBounds[iBase];
        bounds[bBase + 1] = itemBounds[iBase + 1];
        bounds[bBase + 2] = itemBounds[iBase + 2];
        bounds[bBase + 3] = itemBounds[iBase + 3];
        bounds[bBase + 4] = itemBounds[iBase + 4];
        bounds[bBase + 5] = itemBounds[iBase + 5];
        left[node] = -1 - item; // negative encoded leaf index
        right[node] = -1;
        return node;
      }

      final first = order[start] * 6;
      var minX = itemBounds[first], minY = itemBounds[first + 1], minZ = itemBounds[first + 2];
      var maxX = itemBounds[first + 3], maxY = itemBounds[first + 4], maxZ = itemBounds[first + 5];
      for (var i = start + 1; i < end; i++) {
        final ib = order[i] * 6;
        if (itemBounds[ib] < minX) minX = itemBounds[ib];
        if (itemBounds[ib + 1] < minY) minY = itemBounds[ib + 1];
        if (itemBounds[ib + 2] < minZ) minZ = itemBounds[ib + 2];
        if (itemBounds[ib + 3] > maxX) maxX = itemBounds[ib + 3];
        if (itemBounds[ib + 4] > maxY) maxY = itemBounds[ib + 4];
        if (itemBounds[ib + 5] > maxZ) maxZ = itemBounds[ib + 5];
      }
      bounds[bBase] = minX;
      bounds[bBase + 1] = minY;
      bounds[bBase + 2] = minZ;
      bounds[bBase + 3] = maxX;
      bounds[bBase + 4] = maxY;
      bounds[bBase + 5] = maxZ;

      final count = end - start;
      var mid = (start + end) >> 1;
      if (count > 16 && binCounts != null && binBounds != null && leftArea != null && leftCounts != null) {
        // 8-bin Surface Area Heuristic (SAH) across all 3 axes.
        var bestCost = double.infinity;
        var bestAxis = -1;
        var bestSplitBin = -1;
        var bestCMin = 0.0;
        var bestScale = 0.0;

        for (var axis = 0; axis < 3; axis++) {
          var cMin = double.infinity;
          var cMax = double.negativeInfinity;
          for (var i = start; i < end; i++) {
            final ib = order[i] * 6 + axis;
            final c = itemBounds[ib] + itemBounds[ib + 3]; // 2 * centroid
            if (c < cMin) cMin = c;
            if (c > cMax) cMax = c;
          }
          final span = cMax - cMin;
          if (span < 1e-9) continue;

          binCounts.fillRange(0, sahBins, 0);
          final scale = sahBins / span;
          for (var i = start; i < end; i++) {
            final ib = order[i] * 6;
            final c = itemBounds[ib + axis] + itemBounds[ib + axis + 3];
            var b = ((c - cMin) * scale).toInt();
            if (b >= sahBins) b = sahBins - 1;
            final bb = b * 6;
            if (binCounts[b] == 0) {
              binBounds[bb] = itemBounds[ib];
              binBounds[bb + 1] = itemBounds[ib + 1];
              binBounds[bb + 2] = itemBounds[ib + 2];
              binBounds[bb + 3] = itemBounds[ib + 3];
              binBounds[bb + 4] = itemBounds[ib + 4];
              binBounds[bb + 5] = itemBounds[ib + 5];
            } else {
              if (itemBounds[ib] < binBounds[bb]) binBounds[bb] = itemBounds[ib];
              if (itemBounds[ib + 1] < binBounds[bb + 1]) binBounds[bb + 1] = itemBounds[ib + 1];
              if (itemBounds[ib + 2] < binBounds[bb + 2]) binBounds[bb + 2] = itemBounds[ib + 2];
              if (itemBounds[ib + 3] > binBounds[bb + 3]) binBounds[bb + 3] = itemBounds[ib + 3];
              if (itemBounds[ib + 4] > binBounds[bb + 4]) binBounds[bb + 4] = itemBounds[ib + 4];
              if (itemBounds[ib + 5] > binBounds[bb + 5]) binBounds[bb + 5] = itemBounds[ib + 5];
            }
            binCounts[b]++;
          }

          var lx0 = double.infinity, ly0 = double.infinity, lz0 = double.infinity;
          var lx1 = double.negativeInfinity, ly1 = double.negativeInfinity, lz1 = double.negativeInfinity;
          var lCount = 0;
          for (var b = 0; b < sahBins - 1; b++) {
            if (binCounts[b] > 0) {
              final bb = b * 6;
              if (binBounds[bb] < lx0) lx0 = binBounds[bb];
              if (binBounds[bb + 1] < ly0) ly0 = binBounds[bb + 1];
              if (binBounds[bb + 2] < lz0) lz0 = binBounds[bb + 2];
              if (binBounds[bb + 3] > lx1) lx1 = binBounds[bb + 3];
              if (binBounds[bb + 4] > ly1) ly1 = binBounds[bb + 4];
              if (binBounds[bb + 5] > lz1) lz1 = binBounds[bb + 5];
              lCount += binCounts[b];
            }
            leftCounts[b] = lCount;
            leftArea[b] = lCount == 0 ? 0.0 : halfArea(lx0, ly0, lz0, lx1, ly1, lz1);
          }

          var rx0 = double.infinity, ry0 = double.infinity, rz0 = double.infinity;
          var rx1 = double.negativeInfinity, ry1 = double.negativeInfinity, rz1 = double.negativeInfinity;
          var rCount = 0;
          for (var b = sahBins - 1; b > 0; b--) {
            if (binCounts[b] > 0) {
              final bb = b * 6;
              if (binBounds[bb] < rx0) rx0 = binBounds[bb];
              if (binBounds[bb + 1] < ry0) ry0 = binBounds[bb + 1];
              if (binBounds[bb + 2] < rz0) rz0 = binBounds[bb + 2];
              if (binBounds[bb + 3] > rx1) rx1 = binBounds[bb + 3];
              if (binBounds[bb + 4] > ry1) ry1 = binBounds[bb + 4];
              if (binBounds[bb + 5] > rz1) rz1 = binBounds[bb + 5];
              rCount += binCounts[b];
            }
            final lc = leftCounts[b - 1];
            if (lc == 0 || rCount == 0) continue;
            final cost = lc * leftArea[b - 1] + rCount * halfArea(rx0, ry0, rz0, rx1, ry1, rz1);
            if (cost < bestCost) {
              bestCost = cost;
              bestAxis = axis;
              bestSplitBin = b;
              bestCMin = cMin;
              bestScale = scale;
            }
          }
        }

        if (bestAxis >= 0) {
          var i = start;
          var j = end - 1;
          while (i <= j) {
            final ib = order[i] * 6 + bestAxis;
            var b = ((itemBounds[ib] + itemBounds[ib + 3] - bestCMin) * bestScale).toInt();
            if (b >= sahBins) b = sahBins - 1;
            if (b < bestSplitBin) {
              i++;
            } else {
              final tmp = order[i];
              order[i] = order[j];
              order[j] = tmp;
              j--;
            }
          }
          if (i > start && i < end) {
            mid = i;
            left[node] = buildRange(start, mid);
            right[node] = buildRange(mid, end);
            return node;
          }
        }
      }

      final dx = maxX - minX, dy = maxY - minY, dz = maxZ - minZ;
      final axis = dx >= dy && dx >= dz
          ? 0
          : dy >= dz
          ? 1
          : 2;
      _nthElement(order, itemBounds, axis, start, end, mid);
      left[node] = buildRange(start, mid);
      right[node] = buildRange(mid, end);
      return node;
    }

    buildRange(0, n);
    return VoxelShapeBvh._(nodeCount, bounds, left, right, shapes ?? const []);
  }

  VoxelShapeBvh._(this._nodeCount, this._bounds, this._left, this._right, this._shapes);

  final int _nodeCount;
  final Float64List _bounds;
  final Int32List _left;
  final Int32List _right;
  final List<VoxelAnalyticalShape> _shapes;
  final Int32List _stack = Int32List(64);

  /// Linear-time Quickselect placing the [nth] order item around longest-axis center.
  static void _nthElement(Int32List order, Float64List itemBounds, int axis, int start, int end, int nth) {
    double center(int item) {
      final b = item * 6 + axis;
      return itemBounds[b] + itemBounds[b + 3];
    }

    var lo = start, hi = end - 1;
    while (lo < hi) {
      final mid = (lo + hi) >> 1;
      final pivot = center(order[mid]);
      var left = lo, right = hi;
      while (left <= right) {
        while (center(order[left]) < pivot) {
          left++;
        }
        while (center(order[right]) > pivot) {
          right--;
        }
        if (left <= right) {
          final tmp = order[left];
          order[left] = order[right];
          order[right] = tmp;
          left++;
          right--;
        }
      }
      if (right < nth) lo = left;
      if (nth < left) hi = right;
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  double _nodeEntry(int node, double ox, double oy, double oz, double invDx, double invDy, double invDz) {
    final b = node * 6;
    var near = 0.0, far = 1.0 - 1e-6;

    if (invDx.isNaN) {
      if (ox < _bounds[b] || ox > _bounds[b + 3]) return double.infinity;
    } else {
      final t1 = (_bounds[b] - ox) * invDx;
      final t2 = (_bounds[b + 3] - ox) * invDx;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return double.infinity;
    }

    if (invDy.isNaN) {
      if (oy < _bounds[b + 1] || oy > _bounds[b + 4]) return double.infinity;
    } else {
      final t1 = (_bounds[b + 1] - oy) * invDy;
      final t2 = (_bounds[b + 4] - oy) * invDy;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return double.infinity;
    }

    if (invDz.isNaN) {
      if (oz < _bounds[b + 2] || oz > _bounds[b + 5]) return double.infinity;
    } else {
      final t1 = (_bounds[b + 2] - oz) * invDz;
      final t2 = (_bounds[b + 5] - oz) * invDz;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return double.infinity;
    }
    return near;
  }

  /// Whether the segment `origin -> origin + direction` is obstructed (`t < 1 - 1e-6`).
  bool obstructs(vm.Vector3 origin, vm.Vector3 direction) {
    if (_nodeCount == 0) return false;
    final ox = origin.x, oy = origin.y, oz = origin.z;
    final dx = direction.x, dy = direction.y, dz = direction.z;
    final invDx = dx.abs() < 1e-12 ? double.nan : 1.0 / dx;
    final invDy = dy.abs() < 1e-12 ? double.nan : 1.0 / dy;
    final invDz = dz.abs() < 1e-12 ? double.nan : 1.0 / dz;
    if (_nodeEntry(0, ox, oy, oz, invDx, invDy, invDz) > 1.0) return false;

    final hasShapes = _shapes.isNotEmpty;
    var stack = _stack;
    var sp = 1;
    stack[0] = 0;

    while (sp > 0) {
      final node = stack[--sp];
      final l = _left[node];
      if (l < 0) {
        final itemIndex = -1 - l;
        if (!hasShapes) return true;
        final shape = _shapes[itemIndex];
        // Leaf AABB was already proved intersecting [0, 1 - 1e-6] by _nodeEntry.
        if (shape.isBox) return true;
        final t = shape.rayEntryWithInvDir(ox, oy, oz, dx, dy, dz, invDx, invDy, invDz, maxDistance: 1.0);
        if (t != null && t < 1.0 - 1e-6) return true;
        continue;
      }
      final r = _right[node];
      final tl = _nodeEntry(l, ox, oy, oz, invDx, invDy, invDz);
      final tr = _nodeEntry(r, ox, oy, oz, invDx, invDy, invDz);
      if (tl <= 1.0 && tr <= 1.0) {
        if (sp + 2 > stack.length) {
          stack = Int32List(stack.length * 2)..setAll(0, stack);
        }
        // Push farther child first so the LIFO stack pops the nearer child first.
        if (tl <= tr) {
          stack[sp++] = r;
          stack[sp++] = l;
        } else {
          stack[sp++] = l;
          stack[sp++] = r;
        }
      } else if (tl <= 1.0) {
        if (sp == stack.length) {
          stack = Int32List(stack.length * 2)..setAll(0, stack);
        }
        stack[sp++] = l;
      } else if (tr <= 1.0) {
        if (sp == stack.length) {
          stack = Int32List(stack.length * 2)..setAll(0, stack);
        }
        stack[sp++] = r;
      }
    }
    return false;
  }
}
