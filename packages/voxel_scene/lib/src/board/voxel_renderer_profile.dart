import 'package:voxel_engine/core.dart';

/// Preparation and frame-upload profiling counters for `VoxelRenderer`.
final class VoxelRendererProfile {
  VoxelRendererProfile() : startMicros = preparationNowMicros();

  final int startMicros;
  int regionSyncMicros = 0;
  int jobSetupMicros = 0;
  int jobWallMicros = 0;
  int uploadWaitMicros = 0;
  int uploadSliceWaitMicros = 0;
  int uploadCpuMicros = 0;
  int dispatches = 0;
  int uploadSlices = 0;
  int emptyCompletions = 0;
  int lastCommitMicros = 0;

  Map<String, Object?> toStatsMap() => {
    'preparationProfiling': voxelPreparationProfiling,
    'preparationRegionSyncCpuMs': regionSyncMicros / 1000,
    'preparationJobBuildCpuMs': jobSetupMicros / 1000,
    'preparationWorkerRoundTripMs': jobWallMicros / 1000,
    'preparationUploadQueueWaitMs': uploadWaitMicros / 1000,
    'preparationUploadSliceWaitMs': uploadSliceWaitMicros / 1000,
    'preparationGeometrySetupCpuMs': uploadCpuMicros / 1000,
    'preparationDispatches': dispatches,
    'preparationUploadSlices': uploadSlices,
    'preparationEmptyCompletionSlices': emptyCompletions,
    'preparationLastMeshResidentMs': lastCommitMicros == 0 ? 0 : (lastCommitMicros - startMicros) / 1000,
  };
}
