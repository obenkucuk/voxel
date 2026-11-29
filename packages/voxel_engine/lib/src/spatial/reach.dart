import 'package:vector_math/vector_math.dart';

import '../core/voxel_block_table.dart';
import 'block_raycast.dart';
import 'voxel_body.dart';

/// Shared reach helpers for targeting blocks and entities without acting through walls.
abstract final class Reach {
  /// Distance to the first non-air, non-liquid block within [maxDist], or [double.infinity].
  static double toBlock(VoxelQuery world, Vector3 origin, Vector3 dir, double maxDist) =>
      VoxelRaycast.solid(world, origin, dir, maxDist)?.distance ?? double.infinity;

  /// Distance to the first solid collision box within [maxDist], or [double.infinity].
  static double toBarrier(VoxelQuery world, Vector3 origin, Vector3 dir, double maxDist) =>
      VoxelRaycast.barrier(world, origin, dir, maxDist) ?? double.infinity;

  /// Nearest body in [bodies] hit before [blockedAt] and within [maxDist].
  static T? nearestBody<T extends VoxelBody>(
    Iterable<T> bodies,
    Vector3 origin,
    Vector3 dir, {
    required double maxDist,
    double blockedAt = double.infinity,
    double inflate = 0.0,
    bool Function(T body)? accepts,
  }) {
    T? best;
    var bestD = maxDist < blockedAt ? maxDist : blockedAt;
    for (final body in bodies) {
      if (accepts != null && !accepts(body)) continue;
      final d = body.rayDistance(origin, dir, inflate);
      if (d >= 0.0 && d < bestD) {
        bestD = d;
        best = body;
      }
    }
    return best;
  }
}
