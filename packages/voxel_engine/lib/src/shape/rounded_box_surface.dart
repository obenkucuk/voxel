import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

import 'rounded_box_template.dart';

/// Convex surface of the rendered template, shared by picking and endpoints.
/// Facet directions do not depend on a positive radius, so derive them once.
final roundedBoxSurface = RoundedBoxSurface._();

/// Faceted convex surface representation of [roundedBoxTemplate] for ray intersection and projection.
final class RoundedBoxSurface {
  factory RoundedBoxSurface._() {
    final vertices = roundedBoxTemplate.vertices;
    final indices = roundedBoxTemplate.indices;
    final normals = <vm.Vector3>[];
    final anchors = <double>[];
    final radii = <double>[];
    vm.Vector3 read(int index) => vm.Vector3(vertices[index], vertices[index + 1], vertices[index + 2]);
    for (var i = 0; i < indices.length; i += 3) {
      final aIndex = indices[i] * 6;
      final bIndex = indices[i + 1] * 6;
      final cIndex = indices[i + 2] * 6;
      final anchor = read(aIndex), outward = read(aIndex + 3);
      final a = (anchor + outward) * .25;
      final b = (read(bIndex) + read(bIndex + 3)) * .25;
      final c = (read(cIndex) + read(cIndex + 3)) * .25;
      final normal = (b - a).cross(c - a)..normalize();
      if (normal.dot(outward) < 0) normal.negate();
      final anchorDot = normal.dot(anchor);
      final radiusDot = normal.dot(outward);
      var duplicate = false;
      for (var j = 0; j < normals.length; j++) {
        if ((normals[j] - normal).length2 < 1e-12 &&
            (anchors[j] - anchorDot).abs() < 1e-6 &&
            (radii[j] - radiusDot).abs() < 1e-6) {
          duplicate = true;
          break;
        }
      }
      if (!duplicate) {
        normals.add(normal);
        anchors.add(anchorDot);
        radii.add(radiusDot);
      }
    }
    final count = normals.length;
    final data = Float64List(count * 5);
    final axes = Int8List(count * 2);
    for (var i = 0; i < count; i++) {
      final n = normals[i];
      final base = i * 5;
      data[base] = n.x;
      data[base + 1] = n.y;
      data[base + 2] = n.z;
      data[base + 3] = anchors[i];
      data[base + 4] = radii[i];
      var majorAxis = 0;
      if (n.y.abs() > n.x.abs()) majorAxis = 1;
      if (n.z.abs() > (majorAxis == 0 ? n.x.abs() : n.y.abs())) majorAxis = 2;
      final majorVal = majorAxis == 0 ? n.x : (majorAxis == 1 ? n.y : n.z);
      axes[i * 2] = majorAxis;
      axes[i * 2 + 1] = majorVal < 0 ? -1 : 1;
    }
    return RoundedBoxSurface._raw(data, axes, count);
  }

  const RoundedBoxSurface._raw(this._facetData, this._facetAxes, this._facetCount);

  /// Contiguous `[nx, ny, nz, anchorDot, radiusDot]` per facet (zero pointer chasing).
  final Float64List _facetData;

  /// Precomputed `[majorAxis, majorSign]` per facet.
  final Int8List _facetAxes;
  final int _facetCount;

  /// Origin uses cube-local [0,1] coordinates. Distances parameterize the
  /// original direction, matching DDA and its maxDistance bound.
  ({int axis, int sign, double distance})? intersect(
    List<double> origin,
    List<double> direction,
    double radius,
    double start,
    double end,
  ) => intersectRay(origin[0], origin[1], origin[2], direction[0], direction[1], direction[2], radius, start, end);

  /// Intersects a ray from `([x], [y], [z])` in direction `([dx], [dy], [dz])`
  /// against the rounded unit cube of bevel [radius] within `[start, end]`.
  ({int axis, int sign, double distance})? intersectRay(
    double x,
    double y,
    double z,
    double dx,
    double dy,
    double dz,
    double radius,
    double start,
    double end,
  ) {
    var enter = start, exit = end;
    var normalAxis = 1, normalSign = 1;
    final ox = x - .5, oy = y - .5, oz = z - .5;
    // A point with two coordinates strictly inside the flat core meets only
    // the remaining pair of box planes. Use their original clipping equation
    // so an entry rounded just below start retains the inside-origin normal.
    // The facet clipper treats near-parallel planes as stationary. Reserve
    // their possible drift on very long rays before taking this shortcut.
    final core = .5 - radius - 1e-7 - start.abs() * 1e-11;
    final px = ox + dx * start, py = oy + dy * start, pz = oz + dz * start;
    // Allow cancellation error for rays starting far from the local cube.
    final flatX = px.abs() + ox.abs() * 1e-14 < core;
    final flatY = py.abs() + oy.abs() * 1e-14 < core;
    final flatZ = pz.abs() + oz.abs() * 1e-14 < core;
    if (start <= end &&
        (flatX && flatY || (flatX || flatY) && flatZ) &&
        px.abs() <= .5 &&
        py.abs() <= .5 &&
        pz.abs() <= .5) {
      final axis = !flatX
          ? 0
          : !flatY
          ? 1
          : 2;
      final dir = axis == 0
          ? dx
          : axis == 1
          ? dy
          : dz;
      final origin = axis == 0
          ? ox
          : axis == 1
          ? oy
          : oz;
      if (dir.abs() >= 1e-12) {
        final sign = dir > 0 ? -1 : 1;
        final extent = (.5 - radius) + radius;
        final entry = (extent - sign * origin) / (sign * dir);
        final exit = (extent + sign * origin) / (-sign * dir);
        if (exit >= start) {
          if (entry == start) return (axis: axis, sign: sign, distance: start);
          if (entry < start) return (axis: 1, sign: 1, distance: start);
        }
      }
    }
    final data = _facetData;
    final axes = _facetAxes;
    final halfCore = .5 - radius;
    for (var i = 0, base = 0; i < _facetCount; i++, base += 5) {
      final nx = data[base], ny = data[base + 1], nz = data[base + 2];
      final denominator = nx * dx + ny * dy + nz * dz;
      final offset = data[base + 3] * halfCore + data[base + 4] * radius;
      final remaining = offset - nx * ox - ny * oy - nz * oz;
      if (denominator.abs() < 1e-12) {
        if (remaining < 0) return null;
        continue;
      }
      final crossing = remaining / denominator;
      if (denominator < 0) {
        if (crossing >= enter) {
          enter = crossing;
          normalAxis = axes[i * 2];
          normalSign = axes[i * 2 + 1];
        }
      } else if (crossing < exit) {
        exit = crossing;
      }
      if (enter > exit) return null;
    }
    return (axis: normalAxis, sign: normalSign, distance: enter);
  }

  /// Projects a face sample relative to cube center onto the same faceted
  /// surface as the mesh. The small outward bias avoids self-occlusion.
  vm.Vector3 project(vm.Vector3 sample, double radius) {
    final halfCore = .5 - radius;
    final core = vm.Vector3(
      sample.x.clamp(-halfCore, halfCore),
      sample.y.clamp(-halfCore, halfCore),
      sample.z.clamp(-halfCore, halfCore),
    );
    final direction = sample - core
      ..normalize();
    final dx = direction.x, dy = direction.y, dz = direction.z;
    final cx = core.x, cy = core.y, cz = core.z;
    final data = _facetData;
    var distance = double.infinity;
    for (var i = 0, base = 0; i < _facetCount; i++, base += 5) {
      final nx = data[base], ny = data[base + 1], nz = data[base + 2];
      final denominator = nx * dx + ny * dy + nz * dz;
      if (denominator > 1e-12) {
        final offset = data[base + 3] * halfCore + data[base + 4] * radius;
        distance = math.min(distance, (offset - (nx * cx + ny * cy + nz * cz)) / denominator);
      }
    }
    return core + direction * (distance + .00001);
  }
}
