import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

import 'rounded_box_template.dart';
import 'voxel_backing_junction.dart';

enum _AnalyticalKind { box, roundedBox, boxes, backingCap }

/// Precomputed unique facet normals & offsets of `roundedBoxTemplate`.
final Float64List _roundedFacetData = _buildRoundedFacetData();

Float64List _buildRoundedFacetData() {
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
      0,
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
      0,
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

  /// Convex partial junction cap derived analytically from `backingJunctionTemplate(mask)`.
  factory VoxelAnalyticalShape.backingCap(vm.Aabb3 bounds, int mask) {
    if (mask == 255) return VoxelAnalyticalShape.box(bounds);
    return VoxelAnalyticalShape._(
      _AnalyticalKind.backingCap,
      vm.Aabb3.minMax(bounds.min.clone(), bounds.max.clone()),
      bounds.min.x,
      bounds.min.y,
      bounds.min.z,
      bounds.max.x,
      bounds.max.y,
      bounds.max.z,
      0.0,
      null,
      mask,
    );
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
  ) : this._(_AnalyticalKind.box, bounds, minX, minY, minZ, maxX, maxY, maxZ, radius, null, 0);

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
    this.junctionMask,
  ) : _scratchIntervals = _boxes == null ? null : Float64List(_boxes.length ~/ 3);

  final _AnalyticalKind _kind;

  /// Overall world-space AABB enclosing this shape.
  final vm.Aabb3 bounds;
  final double _minX, _minY, _minZ, _maxX, _maxY, _maxZ;
  final double _radius;
  final Float64List? _boxes;
  final Float64List? _scratchIntervals;

  /// Non-zero for partial backing junction caps (`1..254`).
  final int junctionMask;

  /// Corner radius used when constructed via [VoxelAnalyticalShape.roundedBox].
  double get radius => _radius;

  /// Raw `[minX, minY, minZ, maxX, maxY, maxZ, ...]` parts if compound.
  Float64List? get compoundPartCoords => _boxes;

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
    double dx,
    double dy,
    double dz,
  ) {
    var near = double.negativeInfinity;
    var far = double.infinity;

    if (dx.abs() < 1e-12) {
      if (ox < minX || ox > maxX) return null;
    } else {
      final inv = 1.0 / dx;
      final t1 = (minX - ox) * inv;
      final t2 = (maxX - ox) * inv;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return null;
    }

    if (dy.abs() < 1e-12) {
      if (oy < minY || oy > maxY) return null;
    } else {
      final inv = 1.0 / dy;
      final t1 = (minY - oy) * inv;
      final t2 = (maxY - oy) * inv;
      near = math.max(near, math.min(t1, t2));
      far = math.min(far, math.max(t1, t2));
      if (near > far) return null;
    }

    if (dz.abs() < 1e-12) {
      if (oz < minZ || oz > maxZ) return null;
    } else {
      final inv = 1.0 / dz;
      final t1 = (minZ - oz) * inv;
      final t2 = (maxZ - oz) * inv;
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
    if (maxDistance.isNaN || maxDistance < 0) return null;
    final ox = origin.x, oy = origin.y, oz = origin.z;
    final dx = direction.x, dy = direction.y, dz = direction.z;

    switch (_kind) {
      case _AnalyticalKind.box:
        final hit = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, dx, dy, dz);
        if (hit == null) return null;
        final (near, far) = hit;
        if (far < 0) return null;
        final t = near >= -1e-9 ? (near < 0 ? 0.0 : near) : far;
        return t <= maxDistance ? t : null;

      case _AnalyticalKind.roundedBox:
        // Fast 3-slab AABB reject skips ~60%+ of miss rays and gives exact hit
        // immediately whenever the ray hits the unchamfered flat face interior.
        final broad = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, dx, dy, dz);
        if (broad == null || broad.$2 < 0) return null;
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
        // Clip against remaining chamfer planes (indices 6..25 are edge/corner bevels).
        final facets = _roundedFacetData;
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
        final broad = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, dx, dy, dz);
        if (broad == null || broad.$2 < 0) return null;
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
            dx,
            dy,
            dz,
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

      case _AnalyticalKind.backingCap:
        final broad = _slabInterval(_minX, _minY, _minZ, _maxX, _maxY, _maxZ, ox, oy, oz, dx, dy, dz);
        if (broad == null || broad.$2 < 0) return null;
        final template = backingJunctionTemplate(junctionMask);
        if (template == null) return null;
        double? nearest;
        for (final tri in template.triangles) {
          final ax = (tri.a & 1) == 0 ? _minX : _maxX;
          final ay = (tri.a & 2) == 0 ? _minY : _maxY;
          final az = (tri.a & 4) == 0 ? _minZ : _maxZ;
          final bx = (tri.b & 1) == 0 ? _minX : _maxX;
          final by = (tri.b & 2) == 0 ? _minY : _maxY;
          final bz = (tri.b & 4) == 0 ? _minZ : _maxZ;
          final cx = (tri.c & 1) == 0 ? _minX : _maxX;
          final cy = (tri.c & 2) == 0 ? _minY : _maxY;
          final cz = (tri.c & 4) == 0 ? _minZ : _maxZ;
          final ux = bx - ax, uy = by - ay, uz = bz - az;
          final vx = cx - ax, vy = cy - ay, vz = cz - az;
          final nx = uy * vz - uz * vy, ny = uz * vx - ux * vz, nz = ux * vy - uy * vx;
          if (nx * nx + ny * ny + nz * nz <= 1e-20) continue;
          final hx = dy * vz - dz * vy, hy = dz * vx - dx * vz, hz = dx * vy - dy * vx;
          final det = ux * hx + uy * hy + uz * hz;
          if (det.abs() < 1e-12) continue;
          final sx = ox - ax, sy = oy - ay, sz = oz - az;
          final u = (sx * hx + sy * hy + sz * hz) / det;
          if (u < -1e-8 || u > 1 + 1e-8) continue;
          final qx = sy * uz - sz * uy, qy = sz * ux - sx * uz, qz = sx * uy - sy * ux;
          final v = (dx * qx + dy * qy + dz * qz) / det;
          if (v < -1e-8 || u + v > 1 + 1e-8) continue;
          final t = (vx * qx + vy * qy + vz * qz) / det;
          if (t >= 0 && t <= maxDistance && (nearest == null || t < nearest)) {
            nearest = t;
          }
        }
        return nearest;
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
    if (_kind != _AnalyticalKind.backingCap) {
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
    final template = backingJunctionTemplate(junctionMask);
    if (template == null) return const [];
    final out = <vm.Vector3>[];
    for (final tri in template.triangles) {
      double coordOf(int id) => switch (axis) {
        0 => (id & 1) == 0 ? _minX : _maxX,
        1 => (id & 2) == 0 ? _minY : _maxY,
        _ => (id & 4) == 0 ? _minZ : _maxZ,
      };
      if ((coordOf(tri.a) - coord).abs() >= eps ||
          (coordOf(tri.b) - coord).abs() >= eps ||
          (coordOf(tri.c) - coord).abs() >= eps) {
        continue;
      }
      vm.Vector3 pt(int id) => vm.Vector3(
        (id & 1) == 0 ? _minX : _maxX,
        (id & 2) == 0 ? _minY : _maxY,
        (id & 4) == 0 ? _minZ : _maxZ,
      );
      final a = pt(tri.a), b = pt(tri.b), c = pt(tri.c);
      final n = (b - a).cross(c - a);
      if (n.length2 <= 1e-20) continue;
      out.add(n..normalize());
    }
    return out;
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VoxelAnalyticalShape ||
        _kind != other._kind ||
        _radius != other._radius ||
        junctionMask != other.junctionMask ||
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
    junctionMask,
    _boxes?.length,
  );
}
