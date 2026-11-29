import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

/// Conservative camera and directional-shadow interest volume. This does not
/// claim occlusion by other voxels; cavities and rear-facing casters stay safe.
final class VoxelFrustum {
  /// Creates a SIMD-accelerated frustum and directional shadow caster volume
  /// from camera [frustum] and [lightTravel] direction.
  factory VoxelFrustum(vm.Frustum frustum, vm.Vector3 lightTravel) {
    final p0 = frustum.plane0, p1 = frustum.plane1, p2 = frustum.plane2;
    final p3 = frustum.plane3, p4 = frustum.plane4, p5 = frustum.plane5;
    final n0 = p0.normal, n1 = p1.normal, n2 = p2.normal;
    final n3 = p3.normal, n4 = p4.normal, n5 = p5.normal;
    final nx0 = Float32x4(n0.x, n1.x, n2.x, n3.x);
    final ny0 = Float32x4(n0.y, n1.y, n2.y, n3.y);
    final nz0 = Float32x4(n0.z, n1.z, n2.z, n3.z);
    final c0 = Float32x4(p0.constant, p1.constant, p2.constant, p3.constant);

    // Pad lanes 2 & 3 with planes 4 & 5 so all 4 SIMD lanes hold valid planes.
    final nx1 = Float32x4(n4.x, n5.x, n4.x, n5.x);
    final ny1 = Float32x4(n4.y, n5.y, n4.y, n5.y);
    final nz1 = Float32x4(n4.z, n5.z, n4.z, n5.z);
    final c1 = Float32x4(p4.constant, p5.constant, p4.constant, p5.constant);

    final t = lightTravel.normalized();
    final slopes = Float64List(6)
      ..[0] = n0.dot(t)
      ..[1] = n1.dot(t)
      ..[2] = n2.dot(t)
      ..[3] = n3.dot(t)
      ..[4] = n4.dot(t)
      ..[5] = n5.dot(t);

    return VoxelFrustum._(
      nx0,
      ny0,
      nz0,
      c0,
      nx0.abs(),
      ny0.abs(),
      nz0.abs(),
      nx1,
      ny1,
      nz1,
      c1,
      nx1.abs(),
      ny1.abs(),
      nz1.abs(),
      slopes,
    );
  }

  const VoxelFrustum._(
    this._nx0,
    this._ny0,
    this._nz0,
    this._c0,
    this._absNx0,
    this._absNy0,
    this._absNz0,
    this._nx1,
    this._ny1,
    this._nz1,
    this._c1,
    this._absNx1,
    this._absNy1,
    this._absNz1,
    this._slopes,
  );

  static final Float32x4 _zero = Float32x4.zero();

  final Float32x4 _nx0, _ny0, _nz0, _c0, _absNx0, _absNy0, _absNz0;
  final Float32x4 _nx1, _ny1, _nz1, _c1, _absNx1, _absNy1, _absNz1;
  final Float64List _slopes;

  /// Whether the axis-aligned box with [center] and [half] extents, expanded
  /// by [padding], intersects or lies inside the view frustum.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool sees(vm.Vector3 center, vm.Vector3 half, {double padding = 0}) {
    final cx = Float32x4.splat(center.x);
    final cy = Float32x4.splat(center.y);
    final cz = Float32x4.splat(center.z);
    final hx = Float32x4.splat(half.x);
    final hy = Float32x4.splat(half.y);
    final hz = Float32x4.splat(half.z);
    final pad = Float32x4.splat(padding);
    final d0 = _nx0 * cx + _ny0 * cy + _nz0 * cz + _c0 + _absNx0 * hx + _absNy0 * hy + _absNz0 * hz + pad;
    if (d0.lessThan(_zero).signMask != 0) return false;
    final d1 = _nx1 * cx + _ny1 * cy + _nz1 * cz + _c1 + _absNx1 * hx + _absNy1 * hy + _absNz1 * hz + pad;
    return d1.lessThan(_zero).signMask == 0;
  }

  /// Clip the swept box against all six planes. Any caster whose light ray
  /// can reach the view before the lowest receiver is retained. Plane support
  /// may retain extra boxes, but cannot reject a real box/ray intersection.
  bool castsIntoView(vm.Vector3 center, vm.Vector3 half, {required double maxTravel, double padding = 0}) {
    final cx = Float32x4.splat(center.x);
    final cy = Float32x4.splat(center.y);
    final cz = Float32x4.splat(center.z);
    final hx = Float32x4.splat(half.x);
    final hy = Float32x4.splat(half.y);
    final hz = Float32x4.splat(half.z);
    final pad = Float32x4.splat(padding);
    final d0 = _nx0 * cx + _ny0 * cy + _nz0 * cz + _c0 + _absNx0 * hx + _absNy0 * hy + _absNz0 * hz + pad;
    final d1 = _nx1 * cx + _ny1 * cy + _nz1 * cz + _c1 + _absNx1 * hx + _absNy1 * hy + _absNz1 * hz + pad;
    var enter = 0.0, leave = maxTravel;
    for (var i = 0; i < 6; i++) {
      final distance = switch (i) {
        0 => d0.x,
        1 => d0.y,
        2 => d0.z,
        3 => d0.w,
        4 => d1.x,
        _ => d1.y,
      };
      final slope = _slopes[i];
      if (slope.abs() < 1e-9) {
        if (distance < 0) return false;
      } else if (slope > 0) {
        enter = math.max(enter, -distance / slope);
      } else {
        leave = math.min(leave, -distance / slope);
      }
      if (enter > leave) return false;
    }
    return true;
  }
}
