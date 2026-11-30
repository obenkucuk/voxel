import 'dart:math' as math;

/// Shared worker pool sizing and deterministic spatial shard hashing helpers
/// used by both `ChunkWorkerPool` and `VoxelWorkerPool`.
abstract final class VoxelWorkerSizing {
  /// Recommended worker count (`max(1, cores * 2 ~/ 3)`) for a host with [cores]
  /// logical processors.
  static int workersForCores(int cores) => math.max(1, cores * 2 ~/ 3);

  /// Deterministic spatial shard index in `0 ..< workers` for 2D column chunk
  /// `([cx], [cz])`.
  static int spatialShard2D(int cx, int cz, int workers) =>
      (((cx * 73856093) ^ (cz * 83492791)) & 0x7fffffff) % workers;

  /// Deterministic spatial shard index in `0 ..< workers` for 3D region
  /// `([rx], [ry], [rz])`.
  static int spatialShard3D(int rx, int ry, int rz, int workers) =>
      (((rx * 73856093) ^ (ry * 19349663) ^ (rz * 83492791)) & 0x7fffffff) % workers;
}
