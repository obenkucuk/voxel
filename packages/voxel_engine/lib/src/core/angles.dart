import 'dart:math' as math;

import 'package:vector_math/vector_math.dart';

/// Rotation of Euler angles applied Y (`yaw`), then X (`pitch`), then Z (`roll`).
Quaternion eulerYXZ(double x, double y, double z) => eulerYXZInto(Quaternion.identity(), x, y, z);

/// Writes [eulerYXZ] into [out] without allocating and returns it.
Quaternion eulerYXZInto(Quaternion out, double x, double y, double z) {
  final sx = math.sin(x * 0.5);
  final cx = math.cos(x * 0.5);
  final sy = math.sin(y * 0.5);
  final cy = math.cos(y * 0.5);
  final sz = math.sin(z * 0.5);
  final cz = math.cos(z * 0.5);
  final ax = cy * sx;
  final ay = sy * cx;
  final az = -sy * sx;
  final aw = cy * cx;
  return out..setValues(ax * cz + ay * sz, ay * cz - ax * sz, aw * sz + az * cz, aw * cz - az * sz);
}

/// Shortest-arc linear interpolation from [from] to [to] by [t] (radians).
double lerpAngle(double from, double to, double t) {
  var d = (to - from) % (2 * math.pi);
  if (d > math.pi) d -= 2 * math.pi;
  if (d < -math.pi) d += 2 * math.pi;
  return from + d * t;
}

/// Linear interpolation between scalar values [a] and [b] by [t].
double lerpd(double a, double b, double t) => a + (b - a) * t;
