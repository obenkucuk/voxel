import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

import 'rounded_box_template.dart';

enum _AnalyticalKind { box, roundedBox, boxes }

/// Precomputed unique edge/corner bevel facet normals & radius offsets of
/// `roundedBoxTemplate` (excludes the 6 axis-aligned faces already clipped by
/// the AABB slab test).
final Float64List _roundedBevelFacets = _buildRoundedBevelFacets();

Float64List _buildRoundedBevelFacets() {
  final vertices = roundedBoxTemplate.vertices;
  final indices = roundedBoxTemplate.indices;
  final normals = <vm.Vector3>[];
  final anchorDots = <double>[];
  final radiusDots = <double>[];
  vm.Vector3 read(int index) => vm.Vector3(vertices[index], vertices[index + 1], vertices[index + 2]);
  for (var i = 0; i < indices.length; i += 3) {
    final aIndex = indices[i] * 6;
    final bIndex = indices[i + 1] * 6;
    final cIndex = indices[i + 2] * 6;
    final anchor = read(aIndex), outward = read(aIndex + 3);
    final a = (anchor + outward) * 0.25;
    final b = (read(bIndex) + read(bIndex + 3)) * 0.25;
    final c = (read(cIndex) + read(cIndex + 3)) * 0.25;
    final normal = (b - a).cross(c - a)..normalize();
    if (normal.dot(outward) < 0) normal.negate();
    if (normal.x.abs() > 1.0 - 1e-6 || normal.y.abs() > 1.0 - 1e-6 || normal.z.abs() > 1.0 - 1e-6) {
      continue;
    }
    final aDot = normal.dot(anchor);
    final rDot = normal.dot(outward);
    var duplicate = false;
    for (var j = 0; j < normals.length; j++) {
      if ((normals[j] - normal).length2 < 1e-12 &&
          (anchorDots[j] - aDot).abs() < 1e-6 &&
          (radiusDots[j] - rDot).abs() < 1e-6) {
        duplicate = true;
        break;
      }
    }
    if (!duplicate) {
      normals.add(normal);
      anchorDots.add(aDot);
      radiusDots.add(rDot);
    }
  }
  final out = Float64List(normals.length * 4);
  for (var i = 0; i < normals.length; i++) {
    final base = i * 4;
    out[base] = normals[i].x;
    out[base + 1] = normals[i].y;
    out[base + 2] = normals[i].z;
    out[base + 3] = radiusDots[i];
  }
  return out;
}

/// Analytical, triangle-free geometric representation for board obstacles,
/// extruded compound shapes (`tKey`), ice covers, cropped paths, and seam caps.
///
/// Matches triangle-expanded `roundedBoxTemplate` / `backingJunctionTemplate`
/// intersections down to machine precision while keeping memory `O(boxes)` and
/// eliminating CPU Möller-Trumbore triangle loops.
final class VoxelAnalyticalShape {
  /// Axis-aligned box (`r == 0`).
  factory VoxelAnalyticalShape.box(vm.Aabb3 box) {
    final min = box.min, max = box.max;
    return VoxelAnalyticalShape._box(
      vm.Aabb3.minMax(min.clone(), max.clone()),
      min.x,
      min.y,
      min.z,
      max.x,
      max.y,
      max.z,
      0.0,
    );
  }

  /// Chamfered box matching `roundedBoxTemplate` scaled to [box] with [radius].
  factory VoxelAnalyticalShape.roundedBox(vm.Aabb3 box, double radius) {
    final hx = (box.max.x - box.min.x) * 0.5;
    final hy = (box.max.y - box.min.y) * 0.5;
    final hz = (box.max.z - box.min.z) * 0.5;
    final r = radius.clamp(0.0, math.min(hx, math.min(hy, hz))).toDouble();
    if (r <= 0.0) return VoxelAnalyticalShape.box(box);
    return VoxelAnalyticalShape._(
      _AnalyticalKind.roundedBox,
      vm.Aabb3.minMax(box.min.clone(), box.max.clone()),
      box.min.x,
      box.min.y,
      box.min.z,
      box.max.x,
      box.max.y,
      box.max.z,
      r,
      null,
    );
  }

  /// Compact union of axis-aligned boxes (`Gate`, `Snake`, `tKey`, compound obstacles).
  factory VoxelAnalyticalShape.boxes(List<vm.Aabb3> boxes) {
    assert(boxes.isNotEmpty);
    if (boxes.length == 1) return VoxelAnalyticalShape.box(boxes.first);
    final coords = Float64List(boxes.length * 6);
    final first = boxes.first;
    var minX = first.min.x, minY = first.min.y, minZ = first.min.z;
    var maxX = first.max.x, maxY = first.max.y, maxZ = first.max.z;
    for (var i = 0; i < boxes.length; i++) {
      final b = boxes[i];
      final base = i * 6;
      coords[base] = b.min.x;
      coords[base + 1] = b.min.y;
      coords[base + 2] = b.min.z;
      coords[base + 3] = b.max.x;
      coords[base + 4] = b.max.y;
      coords[base + 5] = b.max.z;
      if (b.min.x < minX) minX = b.min.x;
      if (b.min.y < minY) minY = b.min.y;
      if (b.min.z < minZ) minZ = b.min.z;
      if (b.max.x > maxX) maxX = b.max.x;
      if (b.max.y > maxY) maxY = b.max.y;
      if (b.max.z > maxZ) maxZ = b.max.z;
    }
    return VoxelAnalyticalShape._(
      _AnalyticalKind.boxes,
      vm.Aabb3.minMax(vm.Vector3(minX, minY, minZ), vm.Vector3(maxX, maxY, maxZ)),
      minX,
      minY,
      minZ,
      maxX,
      maxY,
      maxZ,
      0.0,
      coords,
    );
  }

  /// Seamless extruded T-key union: head bar `[x0..x0+1, z0..z3]` + optional stem.
  factory VoxelAnalyticalShape.tKey(vm.Aabb3 box, {required double pitch}) {
    final x0 = box.min.x, x1 = x0 + 1.0, x2 = box.max.x;
    final y0 = box.min.y, y1 = box.max.y;
    final z0 = box.min.z, z1 = z0 + pitch, z2 = z1 + 1.0, z3 = box.max.z;
    if (x2 <= x1 + 1e-9) {
      return VoxelAnalyticalShape.box(box);
    }
    return VoxelAnalyticalShape.boxes([
      vm.Aabb3.minMax(vm.Vector3(x0, y0, z0), vm.Vector3(x1, y1, z3)),
      vm.Aabb3.minMax(vm.Vector3(x1, y0, z1), vm.Vector3(x2, y1, z2)),
    ]);
  }

  VoxelAnalyticalShape._box(
    vm.Aabb3 bounds,
    double minX,
    double minY,
    double minZ,
    double maxX,
    double maxY,
    double maxZ,
    double radius,
  ) : this._(_AnalyticalKind.box, bounds, minX, minY, minZ, maxX, maxY, maxZ, radius, null);

  VoxelAnalyticalShape._(
    this._kind,
    this.bounds,
    this._minX,
    this._minY,
    this._minZ,
    this._maxX,
    this._maxY,
    this._maxZ,
    this._radius,
    this._boxes,
  ) : _scratchIntervals = _boxes == null ? null : Float64List(_boxes.length ~/ 3);

  final _AnalyticalKind _kind;

  /// Overall world-space AABB enclosing this shape.
  final vm.Aabb3 bounds;
  final double _minX, _minY, _minZ, _maxX, _maxY, _maxZ;
  final double _radius;
  final Float64List? _boxes;
  final Float64List? _scratchIntervals;

  /// Corner radius used when constructed via [VoxelAnalyticalShape.roundedBox].
  double get radius => _radius;

  /// True when this shape is a single axis-aligned box matching [bounds] exactly.
  bool get isBox => _kind == _AnalyticalKind.box;

  /// Raw `[minX, minY, minZ, maxX, maxY, maxZ, ...]` parts if compound.
  Float64List? get compoundPartCoords => _boxes;

  @pragma('vm:prefer-inline')
  static (double, double)? _slabInterval(
    double minX,
    double minY,
    double minZ,
    double maxX,
    double maxY,
    double maxZ,
    double ox,
    double oy,
    double oz,
    double invDx,
    double invDy,
    double invDz,
  ) {
    var near = double.negativeInfinity;
    var far = double.infinity;

    if (invDx.isNaN) {
      if (ox < minX || ox > maxX) return null;
    } else {
      final t1 = (minX - ox) * invDx;
      final t2 = (maxX - ox) * invDx;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return null;
    }

    if (invDy.isNaN) {
      if (oy < minY || oy > maxY) return null;
    } else {
      final t1 = (minY - oy) * invDy;
      final t2 = (maxY - oy) * invDy;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return null;
    }

    if (invDz.isNaN) {
      if (oz < minZ || oz > maxZ) return null;
    } else {
      final t1 = (minZ - oz) * invDz;
      final t2 = (maxZ - oz) * invDz;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return null;
    }

    return (near, far);
  }

  /// First boundary crossing along `origin + t * direction` in `[0, maxDistance]`.
  ///
  /// Matches two-sided mesh intersection: rays starting outside hit entry;
  /// rays starting strictly inside hit exit (`t > 0`) on the outer skin of the
  /// contiguous solid.
  double? rayEntry(vm.Vector3 origin, vm.Vector3 direction, {double maxDistance = double.infinity}) {
    final dx = direction.x, dy = direction.y, dz = direction.z;
    return rayEntryWithInvDir(
      origin.x,
      origin.y,
      origin.z,
      dx,
      dy,
      dz,
      dx.abs() < 1e-12 ? double.nan : 1.0 / dx,
      dy.abs() < 1e-12 ? double.nan : 1.0 / dy,
      dz.abs() < 1e-12 ? double.nan : 1.0 / dz,
      maxDistance: maxDistance,
    );
  }

  /// Allocation-free [rayEntry] accepting precomputed reciprocal direction
  /// components (`double.nan` when `|d| < 1e-12`), used by BVH traversal to
  /// avoid redundant divisions per leaf.
  double? rayEntryWithInvDir(
    double ox,
    double oy,
    double oz,
    double dx,
    double dy,
    double dz,
    double invDx,
    double invDy,
    double invDz, {
    double maxDistance = double.infinity,
  }) {
    if (maxDistance.isNaN || maxDistance < 0) return null;

    switch (_kind) {
      case _AnalyticalKind.box:
        final hit = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, invDx, invDy, invDz);
        if (hit == null) return null;
        final (near, far) = hit;
        if (far < 0) return null;
        final t = near >= -1e-9 ? (near < 0 ? 0.0 : near) : far;
        return t <= maxDistance ? t : null;

      case _AnalyticalKind.roundedBox:
        // Fast 3-slab AABB reject skips ~60%+ of miss rays and gives exact hit
        // immediately whenever the ray hits the unchamfered flat face interior.
        final broad = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, invDx, invDy, invDz);
        if (broad == null || broad.$2 < 0 || broad.$1 > maxDistance) return null;
        final cx = (_minX + _maxX) * 0.5;
        final cy = (_minY + _maxY) * 0.5;
        final cz = (_minZ + _maxZ) * 0.5;
        final coreX = (_maxX - _minX) * 0.5 - _radius;
        final coreY = (_maxY - _minY) * 0.5 - _radius;
        final coreZ = (_maxZ - _minZ) * 0.5 - _radius;
        final rx = ox - cx, ry = oy - cy, rz = oz - cz;
        var near = broad.$1;
        var far = broad.$2;
        if (near >= 0) {
          final hx = rx + dx * near;
          final hy = ry + dy * near;
          final hz = rz + dz * near;
          var flatAxes = 0;
          if (hx.abs() < coreX - 1e-7) flatAxes++;
          if (hy.abs() < coreY - 1e-7) flatAxes++;
          if (hz.abs() < coreZ - 1e-7) flatAxes++;
          if (flatAxes >= 2) return near <= maxDistance ? near : null;
        }
        // Clip against edge/corner bevel planes (6 axis faces already clipped above).
        final facets = _roundedBevelFacets;
        for (var i = 0; i < facets.length; i += 4) {
          final nx = facets[i], ny = facets[i + 1], nz = facets[i + 2];
          final denom = nx * dx + ny * dy + nz * dz;
          final offset = nx.abs() * coreX + ny.abs() * coreY + nz.abs() * coreZ + facets[i + 3] * _radius;
          final dist = offset - nx * rx - ny * ry - nz * rz;
          if (denom.abs() < 1e-12) {
            if (dist < -1e-10) return null;
            continue;
          }
          final t = dist / denom;
          if (denom < 0) {
            if (t > near) near = t;
          } else {
            if (t < far) far = t;
          }
          if (near > far + 1e-10) return null;
        }
        if (far < 0) return null;
        final t = near >= -1e-9 ? (near < 0 ? 0.0 : near) : far;
        return t <= maxDistance ? t : null;

      case _AnalyticalKind.boxes:
        // Fast AABB broad reject before testing part intervals.
        final broad = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, invDx, invDy, invDz);
        if (broad == null || broad.$2 < 0 || broad.$1 > maxDistance) return null;
        final boxes = _boxes!;
        final partCount = boxes.length ~/ 6;
        final scratch = _scratchIntervals!;
        double? nearestEntry;
        var insideExit = -1.0;
        var anyInside = false;
        var hitCount = 0;
        for (var i = 0; i < partCount; i++) {
          final base = i * 6;
          final hit = _slabInterval(
            boxes[base],
            boxes[base + 1],
            boxes[base + 2],
            boxes[base + 3],
            boxes[base + 4],
            boxes[base + 5],
            ox,
            oy,
            oz,
            invDx,
            invDy,
            invDz,
          );
          if (hit == null) continue;
          final (near, far) = hit;
          if (far < 0) continue;
          if (near < -1e-9) {
            anyInside = true;
            if (far > insideExit) insideExit = far;
          } else {
            final t0 = near < 0 ? 0.0 : near;
            if (nearestEntry == null || t0 < nearestEntry) nearestEntry = t0;
          }
          scratch[hitCount] = near;
          scratch[partCount + hitCount] = far;
          hitCount++;
        }
        if (hitCount == 0) return null;
        final double t;
        if (!anyInside) {
          t = nearestEntry!;
        } else {
          // Merge seamlessly connected intervals from origin outward (e.g. tKey stem -> head).
          var extended = true;
          while (extended) {
            extended = false;
            for (var i = 0; i < hitCount; i++) {
              if (scratch[i] <= insideExit + 1e-7 && scratch[partCount + i] > insideExit + 1e-9) {
                insideExit = scratch[partCount + i];
                extended = true;
              }
            }
          }
          t = insideExit;
        }
        return t <= maxDistance ? t : null;
    }
  }

  /// Projects a world-space sample radially onto the shape boundary.
  vm.Vector3 project(vm.Vector3 sample) {
    final center = bounds.center;
    final direction = sample - center;
    if (direction.length2 < 1e-20) return sample.clone();
    final t = rayEntry(center, direction);
    return t == null ? sample.clone() : center + direction * (t + 1e-5);
  }

  /// Outward unit face normals on axis plane `pos[axis] == coord` (useful for
  /// invariant verification without storing CPU triangle arrays).
  List<vm.Vector3> faceNormalsOnPlane(int axis, double coord, {double eps = 1e-5}) {
    if ((bounds.min[axis] - coord).abs() < eps) {
      final v = vm.Vector3.zero()..[axis] = -1;
      return [v];
    }
    if ((bounds.max[axis] - coord).abs() < eps) {
      final v = vm.Vector3.zero()..[axis] = 1;
      return [v];
    }
    return const [];
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VoxelAnalyticalShape ||
        _kind != other._kind ||
        _radius != other._radius ||
        _minX != other._minX ||
        _minY != other._minY ||
        _minZ != other._minZ ||
        _maxX != other._maxX ||
        _maxY != other._maxY ||
        _maxZ != other._maxZ) {
      return false;
    }
    final a = _boxes, b = other._boxes;
    if (a == null && b == null) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    _kind,
    _minX,
    _minY,
    _minZ,
    _maxX,
    _maxY,
    _maxZ,
    _radius,
    _boxes?.length,
  );
}
