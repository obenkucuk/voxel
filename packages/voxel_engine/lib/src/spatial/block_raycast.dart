import 'package:vector_math/vector_math.dart';

import '../core/ivec3.dart';
import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';
import '../shape/block_collision.dart';

/// A voxel raycast hit: cell, entered face normal, and ray distance parameter.
final class RayHit {
  /// Creates a raycast hit record for [block] entered through [normal] at
  /// ray [distance].
  const RayHit(this.block, this.normal, this.distance);

  /// Integer coordinates of the hit voxel cell.
  final IVec3 block;

  /// Outward unit normal of the cell face entered by the ray.
  final IVec3 normal;

  /// Distance parameter along the ray from its origin to the hit point.
  final double distance;
}

/// Amanatides & Woo grid ray traversal against a [VoxelQuery] block world.
abstract final class VoxelRaycast {
  /// Shared zero-allocation Amanatides–Woo DDA stepper; [visit] returns `true`
  /// to stop traversal immediately.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static void _traverseDda(
    Vector3 origin,
    Vector3 direction,
    double reachDist,
    bool Function(int bx, int by, int bz, int normalAxis, int normalSign, double travelled) visit, {
    double axisEpsilon = 1e-9,
  }) {
    var bx = origin.x.floor();
    var by = origin.y.floor();
    var bz = origin.z.floor();
    final sx = direction.x > 0.0 ? 1 : -1;
    final sy = direction.y > 0.0 ? 1 : -1;
    final sz = direction.z > 0.0 ? 1 : -1;
    final tdx = direction.x.abs() < axisEpsilon ? double.infinity : (1.0 / direction.x).abs();
    final tdy = direction.y.abs() < axisEpsilon ? double.infinity : (1.0 / direction.y).abs();
    final tdz = direction.z.abs() < axisEpsilon ? double.infinity : (1.0 / direction.z).abs();
    var tmx = _distToBoundary(origin.x, direction.x, bx);
    var tmy = _distToBoundary(origin.y, direction.y, by);
    var tmz = _distToBoundary(origin.z, direction.z, bz);
    var normalAxis = -1;
    var normalSign = 0;
    var travelled = 0.0;
    while (travelled <= reachDist) {
      if (visit(bx, by, bz, normalAxis, normalSign, travelled)) return;
      if (tmx < tmy && tmx < tmz) {
        bx += sx;
        travelled = tmx;
        tmx += tdx;
        normalAxis = 0;
        normalSign = -sx;
      } else if (tmy < tmz) {
        by += sy;
        travelled = tmy;
        tmy += tdy;
        normalAxis = 1;
        normalSign = -sy;
      } else {
        bz += sz;
        travelled = tmz;
        tmz += tdz;
        normalAxis = 2;
        normalSign = -sz;
      }
    }
  }

  /// First non-air, non-liquid cell within [reachDist], or `null`.
  static RayHit? solid(VoxelQuery q, Vector3 origin, Vector3 direction, double reachDist) {
    RayHit? hit;
    _traverseDda(origin, direction, reachDist, (bx, by, bz, normalAxis, normalSign, travelled) {
      final id = q.getBlockXYZ(bx, by, bz);
      if (id != VoxelBlockTable.air && !q.table.isLiquid(id)) {
        final normal = switch (normalAxis) {
          0 => normalSign > 0 ? IVec3.right : IVec3.left,
          1 => normalSign > 0 ? IVec3.up : IVec3.down,
          2 => normalSign > 0 ? IVec3.back : IVec3.forward,
          _ => IVec3.zero,
        };
        hit = RayHit(IVec3(bx, by, bz), normal, travelled);
        return true;
      }
      return false;
    });
    return hit;
  }

  /// First liquid cell along the ray, stopping at solid blocks, or `null`.
  static IVec3? liquid(VoxelQuery q, Vector3 origin, Vector3 direction, double reachDist) {
    IVec3? hit;
    _traverseDda(origin, direction, reachDist, (bx, by, bz, _, _, _) {
      final id = q.getBlockXYZ(bx, by, bz);
      if (q.table.isLiquid(id)) {
        hit = IVec3(bx, by, bz);
        return true;
      }
      return id != VoxelBlockTable.air && q.table.isSolid(id);
    }, axisEpsilon: 0.0);
    return hit;
  }

  /// Ray distance to the nearest solid [CollisionBox], or `null` when clear.
  static double? barrier(
    VoxelQuery q,
    Vector3 origin,
    Vector3 direction,
    double reachDist, {
    bool fenceBarrier = false,
  }) {
    double? hitDistance;
    _traverseDda(origin, direction, reachDist, (bx, by, bz, _, _, _) {
      final boxes = by < 0 ? const [CollisionBox.full] : collisionBoxesAt(q, bx, by, bz, fenceBarrier: fenceBarrier);
      var near = double.infinity;
      for (final box in boxes) {
        final t = _boxEntryAt(box, bx, by, bz, origin, direction);
        if (t > 0.0 && t < near) near = t;
      }
      if (near <= reachDist) {
        hitDistance = near;
        return true;
      }
      return false;
    });
    return hitDistance;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static double _boxEntryAt(CollisionBox box, int bx, int by, int bz, Vector3 origin, Vector3 direction) {
    var near = double.negativeInfinity;
    var far = double.infinity;
    final ox = origin.x - bx, oy = origin.y - by, oz = origin.z - bz;
    for (var axis = 0; axis < 3; axis++) {
      final d = axis == 0 ? direction.x : (axis == 1 ? direction.y : direction.z);
      final o = axis == 0 ? ox : (axis == 1 ? oy : oz);
      final inv = d != 0.0 ? 1.0 / d : double.infinity;
      final a = (box.min(axis) - o) * inv;
      final b = (box.max(axis) - o) * inv;
      final lo = a < b ? a : b;
      final hi = a > b ? a : b;
      if (lo > near) near = lo;
      if (hi < far) far = hi;
      if (near > far) return double.infinity;
    }
    return far >= 0.0 ? (near > 0.0 ? near : 0.0) : double.infinity;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static double _distToBoundary(double o, double d, int cell) {
    if (d.abs() < 1e-9) return double.infinity;
    final next = d > 0.0 ? (cell + 1.0) : cell.toDouble();
    return (next - o) / d;
  }
}
