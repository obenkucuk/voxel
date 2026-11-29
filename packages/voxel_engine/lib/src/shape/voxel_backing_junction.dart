import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;

/// Support corners use x/y/z as bits 0/1/2. Non-joint axes repeat the same
/// occupied source at both geometric corners, lifting edge caps into prisms.
int backingJunctionMask(int qx, int qy, int qz, bool Function(int x, int y, int z) occupied) {
  var mask = 0;
  for (var corner = 0; corner < 8; corner++) {
    if (occupied(
      (qx >> 1) + (qx.isOdd ? corner & 1 : 0),
      (qy >> 1) + (qy.isOdd ? (corner >> 1) & 1 : 0),
      (qz >> 1) + (qz.isOdd ? (corner >> 2) & 1 : 0),
    )) {
      mask |= 1 << corner;
    }
  }
  return mask;
}

typedef BackingJunctionTriangle = ({int a, int b, int c});

/// An axis-aligned hull facet is internal only when the adjacent span has
/// all its vertices on the shared face and occupied support beyond that face.
/// Convexity then proves coverage of the entire triangle, without assumptions
/// about diagonal neighbors or the rest of the junction's hull.
bool backingTriangleCovered(
  BackingJunctionTriangle triangle,
  int qx,
  int qy,
  int qz,
  bool Function(int x, int y, int z) occupied,
) {
  for (var axis = 0; axis < 3; axis++) {
    final bit = 1 << axis;
    final side = triangle.a & bit;
    if (triangle.b & bit != side || triangle.c & bit != side) continue;
    final sign = side == 0 ? -1 : 1;
    final neighbor = backingJunctionMask(
      qx + (axis == 0 ? sign : 0),
      qy + (axis == 1 ? sign : 0),
      qz + (axis == 2 ? sign : 0),
      occupied,
    );
    // Across the face, this span's low corner is the neighbor's high corner.
    final required = (1 << (triangle.a ^ bit)) | (1 << (triangle.b ^ bit)) | (1 << (triangle.c ^ bit));
    if (neighbor & required != required) return false;
    for (var corner = 0; corner < 8; corner++) {
      if (corner & bit == side && neighbor & (1 << corner) != 0) {
        return true;
      }
    }
    return false;
  }
  return false;
}

final _templates = <int, BackingJunctionTemplate?>{};

/// A finite convex closure within a single grown joint span. Full spans are
/// already in the greedy skin. Points, lines and single boundary faces cannot
/// close a seam and are deliberately omitted, preventing detached gray caps.
BackingJunctionTemplate? backingJunctionTemplate(int mask) => _templates.putIfAbsent(mask, () => _buildTemplate(mask));

class BackingJunctionPlane {
  BackingJunctionPlane(vm.Vector3 normal, this.offset) : normal = List<double>.unmodifiable([normal.x, normal.y, normal.z]);
  final List<double> normal;
  final double offset;
}

class BackingJunctionTemplate {
  BackingJunctionTemplate._(this.triangles, this.planes, this.isMembrane);
  final List<BackingJunctionTriangle> triangles;
  final List<BackingJunctionPlane> planes;
  final bool isMembrane;

  /// Coordinates are normalized to this joint's bounds. Scaling the direction
  /// along with the origin preserves the original ray parameter and distance.
  ({double distance, List<double> normal})? intersect(
    List<double> origin,
    List<double> direction,
    double start,
    double end,
  ) => intersectRay(origin[0], origin[1], origin[2], direction[0], direction[1], direction[2], start, end);

  ({double distance, List<double> normal})? intersectRay(
    double ox,
    double oy,
    double oz,
    double dx,
    double dy,
    double dz,
    double start,
    double end,
  ) {
    var enter = start, exit = end;
    List<double> entryNormal = const [0, 1, 0];
    for (final plane in planes) {
      final n = plane.normal;
      final denominator = n[0] * dx + n[1] * dy + n[2] * dz;
      final remaining = plane.offset - n[0] * ox - n[1] * oy - n[2] * oz;
      if (denominator.abs() < 1e-12) {
        if (remaining < -1e-10) return null;
        continue;
      }
      final crossing = remaining / denominator;
      if (denominator < 0) {
        if (crossing >= enter) {
          enter = crossing;
          entryNormal = n;
        }
      } else {
        exit = math.min(exit, crossing);
      }
      if (enter > exit + 1e-10) return null;
    }
    return (distance: enter, normal: entryNormal);
  }
}

vm.Vector3 _point(int corner) =>
    vm.Vector3((corner & 1).toDouble(), ((corner >> 1) & 1).toDouble(), ((corner >> 2) & 1).toDouble());

// Cube corners are exact integers. Keeping primitive integer plane equations
// avoids a normalized float32 normal shifting a CPU hit off its mesh facet.
vm.Vector3 _primitive(vm.Vector3 normal) {
  var divisor = 0;
  for (final value in normal.storage) {
    var a = divisor, b = value.round().abs();
    while (b != 0) {
      final remainder = a % b;
      a = b;
      b = remainder;
    }
    divisor = a;
  }
  if (divisor > 1) normal.scale(1 / divisor);
  return normal;
}

BackingJunctionTemplate? _buildTemplate(int mask) {
  if (mask == 0 || mask == 255) return null;
  final corners = [
    for (var c = 0; c < 8; c++)
      if (mask & (1 << c) != 0) c,
  ];
  if (corners.length < 3) return null;
  final points = {for (final c in corners) c: _point(c)};
  vm.Vector3? firstNormal;
  for (var i = 1; i + 1 < corners.length; i++) {
    final normal = (points[corners[i]]! - points[corners[0]]!).cross(points[corners[i + 1]]! - points[corners[0]]!);
    if (normal.length2 > 1e-12) {
      firstNormal = _primitive(normal);
      break;
    }
  }
  if (firstNormal == null) return null;
  final firstOffset = firstNormal.dot(points[corners[0]]!);
  final membrane = points.values.every((p) => (firstNormal!.dot(p) - firstOffset).abs() < 1e-10);
  if (membrane && [firstNormal.x, firstNormal.y, firstNormal.z].where((v) => v.abs() > 1e-10).length == 1) {
    return null;
  }
  final triangles = <BackingJunctionTriangle>[];
  final planes = <BackingJunctionPlane>[];
  final seen = <String>{};
  List<int> polygon(vm.Vector3 normal, List<int> ids) {
    final center = vm.Vector3.zero();
    for (final c in ids) {
      center.add(points[c]!);
    }
    center.scale(1 / ids.length);
    final u = points[ids.first]! - center
      ..normalize();
    final v = normal.cross(u)..normalize();
    return List<int>.of(ids)..sort((a, b) {
      final pa = points[a]! - center, pb = points[b]! - center;
      return math.atan2(pa.dot(v), pa.dot(u)).compareTo(math.atan2(pb.dot(v), pb.dot(u)));
    });
  }

  void facet(vm.Vector3 normal, double offset, List<int> ids) {
    final key = [...normal.storage, offset].map((v) => (v.abs() < 1e-10 ? 0.0 : v).toStringAsFixed(8)).join(',');
    if (!seen.add(key)) return;
    planes.add(BackingJunctionPlane(normal, offset));
    final ordered = polygon(normal, ids);
    for (var i = 1; i + 1 < ordered.length; i++) {
      triangles.add((a: ordered[0], b: ordered[i], c: ordered[i + 1]));
    }
  }

  if (membrane) {
    facet(firstNormal, firstOffset, corners);
    facet(-firstNormal, -firstOffset, corners);
    final ordered = polygon(firstNormal, corners);
    // The finite polygon's side planes matter: its AABB and plane alone can
    // contain an unsupported half of a diagonal triangular membrane.
    for (var i = 0; i < ordered.length; i++) {
      final a = points[ordered[i]]!;
      final b = points[ordered[(i + 1) % ordered.length]]!;
      final outward = _primitive((b - a).cross(firstNormal));
      planes.add(BackingJunctionPlane(outward, outward.dot(a)));
    }
  } else {
    for (var i = 0; i < corners.length; i++) {
      for (var j = i + 1; j < corners.length; j++) {
        for (var k = j + 1; k < corners.length; k++) {
          final a = points[corners[i]]!;
          final normal = (points[corners[j]]! - a).cross(points[corners[k]]! - a);
          if (normal.length2 < 1e-12) continue;
          _primitive(normal);
          var offset = normal.dot(a), positive = false, negative = false;
          for (final p in points.values) {
            final side = normal.dot(p) - offset;
            if (side > 1e-10) positive = true;
            if (side < -1e-10) negative = true;
          }
          if (positive && negative) continue;
          if (positive) {
            normal.negate();
            offset = -offset;
          }
          facet(normal, offset, [
            for (final c in corners)
              if ((normal.dot(points[c]!) - offset).abs() < 1e-10) c,
          ]);
        }
      }
    }
  }
  return BackingJunctionTemplate._(
    List<BackingJunctionTriangle>.unmodifiable(triangles),
    List<BackingJunctionPlane>.unmodifiable(planes),
    membrane,
  );
}
