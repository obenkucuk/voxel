import 'package:flutter/foundation.dart' show kIsWeb;

/// Immutable budget, cache, and frame-slicing configuration for `VoxelRenderer`.
final class VoxelRendererConfig {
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

  static const defaults = VoxelRendererConfig();

  final int highMeshBudgetBytes;
  final int lowMeshBudgetBytes;
  final int maxReadyMeshes;
  final int maxPreparationMeshes;
  final int readyMeshBudgetBytes;
  final int uploadBudgetMicros;
  final double coldGraceSeconds;
  final int smallMeshBytes;
  final int smallCacheBytes;
  final int smallCacheRegions;
  final Duration lodRecoveryDelay;

  /// Platform-aware resident mesh memory ceiling (32 MiB on Web, 64 MiB on native).
  int get meshBudgetBytes => kIsWeb ? lowMeshBudgetBytes : highMeshBudgetBytes;
}
