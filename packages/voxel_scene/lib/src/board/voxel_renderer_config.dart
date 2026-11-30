import 'package:flutter/foundation.dart' show immutable, kIsWeb;

/// Immutable budget, cache, and frame-slicing configuration for `VoxelRenderer`.
@immutable
final class VoxelRendererConfig {
  /// Creates a renderer configuration with memory, queue, and cache budgets.
  const VoxelRendererConfig({
    this.highMeshBudgetBytes = 64 * 1024 * 1024,
    this.lowMeshBudgetBytes = 32 * 1024 * 1024,
    this.maxReadyMeshes = 4,
    this.maxPreparationMeshes = 16,
    this.readyMeshBudgetBytes = 8 * 1024 * 1024,
    this.uploadBudgetMicros = 2500,
    this.coldGraceSeconds = 2.0,
    this.smallMeshBytes = 4096,
    this.smallCacheBytes = 256 * 1024,
    this.smallCacheRegions = 64,
    this.lodRecoveryDelay = const Duration(seconds: 5),
  });

  /// Default renderer configuration.
  static const defaults = VoxelRendererConfig();

  /// Resident mesh memory budget in bytes for native platforms.
  final int highMeshBudgetBytes;

  /// Resident mesh memory budget in bytes for constrained platforms such as Web.
  final int lowMeshBudgetBytes;

  /// Maximum number of ready and in-flight meshes during steady-state rendering.
  final int maxReadyMeshes;

  /// Maximum number of ready and in-flight meshes during initial preparation.
  final int maxPreparationMeshes;

  /// Maximum total bytes of completed meshes queued for GPU upload.
  final int readyMeshBudgetBytes;

  /// Per-frame CPU time budget for GPU mesh uploads, in microseconds.
  final int uploadBudgetMicros;

  /// Grace period in seconds before evicting offscreen resident meshes.
  final double coldGraceSeconds;

  /// Maximum byte size for a region mesh to qualify for the small cold cache.
  final int smallMeshBytes;

  /// Maximum total bytes retained in the small cold cache.
  final int smallCacheBytes;

  /// Maximum number of regions retained in the small cold cache.
  final int smallCacheRegions;

  /// Idle duration required before probing to reduce adaptive LOD bias.
  final Duration lodRecoveryDelay;

  /// Platform-aware resident mesh memory ceiling (32 MiB on Web, 64 MiB on native).
  int get meshBudgetBytes => kIsWeb ? lowMeshBudgetBytes : highMeshBudgetBytes;
}
