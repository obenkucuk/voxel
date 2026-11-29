import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;

import 'rounded_box_template.dart';

/// Convex surface of the rendered template, shared by picking and endpoints.
/// Facet directions do not depend on a positive radius, so derive them once.
final roundedBoxSurface = RoundedBoxSurface._();

class RoundedBoxSurface {
  RoundedBoxSurface._() {
    final vertices = roundedBoxTemplate.vertices;
    final indices = roundedBoxTemplate.indices;
    final facets = <_Facet>[];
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
      final facet = _Facet(normal, normal.dot(anchor), normal.dot(outward));
      if (!facets.any(
        (old) =>
            (old.normal - normal).length2 < 1e-12 &&
            (old.anchor - facet.anchor).abs() < 1e-6 &&
            (old.radius - facet.radius).abs() < 1e-6,
      )) {
        facets.add(facet);
      }
    }
    _facets = List.unmodifiable(facets);
  }

  late final List<_Facet> _facets;

  /// Origin uses cube-local [0,1] coordinates. Distances parameterize the
  /// original direction, matching DDA and its maxDistance bound.
  ({int axis, int sign, double distance})? intersect(
    List<double> origin,
    List<double> direction,
    double radius,
    double start,
    double end,
  ) => intersectRay(origin[0], origin[1], origin[2], direction[0], direction[1], direction[2], radius, start, end);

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
    for (final facet in _facets) {
      final n = facet.normal;
      final denominator = n.x * dx + n.y * dy + n.z * dz;
      final remaining = facet.offset(radius) - n.x * ox - n.y * oy - n.z * oz;
      if (denominator.abs() < 1e-12) {
        if (remaining < 0) return null;
        continue;
      }
      final crossing = remaining / denominator;
      if (denominator < 0) {
        if (crossing >= enter) {
          enter = crossing;
          normalAxis = 0;
          for (var axis = 1; axis < 3; axis++) {
            if (n[axis].abs() > n[normalAxis].abs()) normalAxis = axis;
          }
          normalSign = n[normalAxis] < 0 ? -1 : 1;
        }
      } else {
        exit = math.min(exit, crossing);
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
    var distance = double.infinity;
    for (final facet in _facets) {
      final denominator = facet.normal.dot(direction);
      if (denominator > 1e-12) {
        distance = math.min(distance, (facet.offset(radius) - facet.normal.dot(core)) / denominator);
      }
    }
    return core + direction * (distance + .00001);
  }
}

class _Facet {
  const _Facet(this.normal, this.anchor, this.radius);
  final vm.Vector3 normal;
  final double anchor, radius;
  double offset(double r) => anchor * (.5 - r) + radius * r;
}
