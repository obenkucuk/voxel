import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;

/// Conservative camera and directional-shadow interest volume. This does not
/// claim occlusion by other voxels; cavities and rear-facing casters stay safe.
class VoxelFrustum {
  VoxelFrustum(vm.Frustum frustum, vm.Vector3 lightTravel)
    : _planes = [frustum.plane0, frustum.plane1, frustum.plane2, frustum.plane3, frustum.plane4, frustum.plane5],
      _travel = lightTravel.normalized();

  final List<vm.Plane> _planes;
  final vm.Vector3 _travel;

  double _support(vm.Plane p, vm.Vector3 c, vm.Vector3 half, double pad) =>
      p.distanceToVector3(c) + p.normal.x.abs() * half.x + p.normal.y.abs() * half.y + p.normal.z.abs() * half.z + pad;

  bool sees(vm.Vector3 center, vm.Vector3 half, {double padding = 0}) {
    for (final plane in _planes) {
      if (_support(plane, center, half, padding) < 0) return false;
    }
    return true;
  }

  /// Clip the swept box against all six planes. Any caster whose light ray
  /// can reach the view before the lowest receiver is retained. Plane support
  /// may retain extra boxes, but cannot reject a real box/ray intersection.
  bool castsIntoView(vm.Vector3 center, vm.Vector3 half, {required double maxTravel, double padding = 0}) {
    var enter = 0.0, leave = maxTravel;
    for (final plane in _planes) {
      final distance = _support(plane, center, half, padding);
      final slope = plane.normal.dot(_travel);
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
