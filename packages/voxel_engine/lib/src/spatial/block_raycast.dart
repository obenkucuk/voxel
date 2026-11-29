import 'package:vector_math/vector_math.dart';

import '../core/ivec3.dart';
import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';
import '../shape/block_collision.dart';

/// A voxel raycast hit: cell, entered face normal, and ray distance parameter.
class RayHit {
  RayHit(this.block, this.normal, this.distance);

  final IVec3 block;
  final IVec3 normal;
  final double distance;
}

/// Amanatides & Woo grid ray traversal against a [VoxelQuery] block world.
abstract final class VoxelRaycast {
  /// First non-air, non-liquid cell within [reachDist], or `null`.
  static RayHit? solid(VoxelQuery q, Vector3 origin, Vector3 direction, double reachDist) {
    var bx = origin.x.floor();
    var by = origin.y.floor();
    var bz = origin.z.floor();
    final sx = direction.x > 0.0 ? 1 : -1;
    final sy = direction.y > 0.0 ? 1 : -1;
    final sz = direction.z > 0.0 ? 1 : -1;
    final tdx = direction.x.abs() < 1e-9 ? double.infinity : (1.0 / direction.x).abs();
    final tdy = direction.y.abs() < 1e-9 ? double.infinity : (1.0 / direction.y).abs();
    final tdz = direction.z.abs() < 1e-9 ? double.infinity : (1.0 / direction.z).abs();
    var tmx = _distToBoundary(origin.x, direction.x, bx);
    var tmy = _distToBoundary(origin.y, direction.y, by);
    var tmz = _distToBoundary(origin.z, direction.z, bz);
    var normal = IVec3.zero;
    var travelled = 0.0;
    while (travelled <= reachDist) {
      final id = q.getBlockXYZ(bx, by, bz);
      if (id != VoxelBlockTable.air && !q.table.isLiquid(id)) {
        return RayHit(IVec3(bx, by, bz), normal, travelled);
      }
      if (tmx < tmy && tmx < tmz) {
        bx += sx;
        travelled = tmx;
        tmx += tdx;
        normal = IVec3(-sx, 0, 0);
      } else if (tmy < tmz) {
        by += sy;
        travelled = tmy;
        tmy += tdy;
        normal = IVec3(0, -sy, 0);
      } else {
        bz += sz;
        travelled = tmz;
        tmz += tdz;
        normal = IVec3(0, 0, -sz);
      }
    }
    return null;
  }

  /// First liquid cell along the ray, stopping at solid blocks, or `null`.
  static IVec3? liquid(VoxelQuery q, Vector3 origin, Vector3 direction, double reachDist) {
    var block = IVec3.floor(origin);
    final stepX = direction.x > 0 ? 1 : -1;
    final stepY = direction.y > 0 ? 1 : -1;
    final stepZ = direction.z > 0 ? 1 : -1;
    final tdx = direction.x == 0 ? double.infinity : (1.0 / direction.x).abs();
    final tdy = direction.y == 0 ? double.infinity : (1.0 / direction.y).abs();
    final tdz = direction.z == 0 ? double.infinity : (1.0 / direction.z).abs();
    var tmx = _distToBoundary(origin.x, direction.x, block.x);
    var tmy = _distToBoundary(origin.y, direction.y, block.y);
    var tmz = _distToBoundary(origin.z, direction.z, block.z);
    var travelled = 0.0;
    while (travelled <= reachDist) {
      final id = q.getBlockXYZ(block.x, block.y, block.z);
      if (q.table.isLiquid(id)) return block;
      if (id != VoxelBlockTable.air && q.table.isSolid(id)) return null;
      if (tmx < tmy && tmx < tmz) {
        block = block + IVec3(stepX, 0, 0);
        travelled = tmx;
        tmx += tdx;
      } else if (tmy < tmz) {
        block = block + IVec3(0, stepY, 0);
        travelled = tmy;
        tmy += tdy;
      } else {
        block = block + IVec3(0, 0, stepZ);
        travelled = tmz;
        tmz += tdz;
      }
    }
    return null;
  }

  /// Ray distance to the nearest solid [CollisionBox], or `null` when clear.
  static double? barrier(
    VoxelQuery q,
    Vector3 origin,
    Vector3 direction,
    double reachDist, {
    bool fenceBarrier = false,
  }) {
    var bx = origin.x.floor();
    var by = origin.y.floor();
    var bz = origin.z.floor();
    final sx = direction.x > 0.0 ? 1 : -1;
    final sy = direction.y > 0.0 ? 1 : -1;
    final sz = direction.z > 0.0 ? 1 : -1;
    final tdx = direction.x.abs() < 1e-9 ? double.infinity : (1.0 / direction.x).abs();
    final tdy = direction.y.abs() < 1e-9 ? double.infinity : (1.0 / direction.y).abs();
    final tdz = direction.z.abs() < 1e-9 ? double.infinity : (1.0 / direction.z).abs();
    var tmx = _distToBoundary(origin.x, direction.x, bx);
    var tmy = _distToBoundary(origin.y, direction.y, by);
    var tmz = _distToBoundary(origin.z, direction.z, bz);
    var travelled = 0.0;
    while (travelled <= reachDist) {
      final boxes = by < 0 ? const [CollisionBox.full] : collisionBoxesAt(q, bx, by, bz, fenceBarrier: fenceBarrier);
      var near = double.infinity;
      for (final box in boxes) {
        final t = _boxEntry(box.shifted(bx, by, bz), origin, direction);
        if (t > 0.0 && t < near) near = t;
      }
      if (near <= reachDist) return near;
      if (tmx < tmy && tmx < tmz) {
        bx += sx;
        travelled = tmx;
        tmx += tdx;
      } else if (tmy < tmz) {
        by += sy;
        travelled = tmy;
        tmy += tdy;
      } else {
        bz += sz;
        travelled = tmz;
        tmz += tdz;
      }
    }
    return null;
  }

  static double _boxEntry(CollisionBox box, Vector3 origin, Vector3 direction) {
    var near = double.negativeInfinity;
    var far = double.infinity;
    for (var axis = 0; axis < 3; axis++) {
      final d = direction[axis];
      final inv = d != 0.0 ? 1.0 / d : double.infinity;
      final a = (box.min(axis) - origin[axis]) * inv;
      final b = (box.max(axis) - origin[axis]) * inv;
      final lo = a < b ? a : b;
      final hi = a > b ? a : b;
      if (lo > near) near = lo;
      if (hi < far) far = hi;
    }
    return far < near || near <= 0.0 ? -1.0 : near;
  }

  static double _distToBoundary(double o, double d, int cell) {
    if (d.abs() < 1e-9) return double.infinity;
    return d > 0.0 ? ((cell + 1.0 - o) / d) : ((cell - o) / d);
  }
}
