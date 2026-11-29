import 'package:voxel_engine/core.dart';

import 'voxel_region_heap.dart';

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

  /// Aggregates per-region occupancy, visibility, and LOD counters for telemetry.
  Map<String, Object?> collectRegionStats(Iterable<VoxelRegion> regions, List<int> supportedDetailSteps) {
    var residentRegions = 0;
    var visibleRegions = 0;
    var shadowOnlyRegions = 0;
    var deferredRegions = 0;
    var dirtyRegions = 0;
    var dirtyNeededRegions = 0;
    var residentFaces = 0;
    var residentTriangles = 0;
    final lodCounts = {for (final step in supportedDetailSteps) '$step': 0};
    for (final region in regions) {
      if (region.renderedStep > 0) {
        residentRegions++;
        final key = '${region.renderedStep}';
        if (lodCounts.containsKey(key)) lodCounts[key] = lodCounts[key]! + 1;
      }
      if (region.visible) visibleRegions++;
      if (region.needed && !region.visible) shadowOnlyRegions++;
      if (!region.needed) deferredRegions++;
      if (region.dirty) {
        dirtyRegions++;
        if (region.needed) dirtyNeededRegions++;
      }
      residentFaces += region.faces;
      residentTriangles += region.triangles;
    }
    return {
      'residentRegions': residentRegions,
      'visibleRegions': visibleRegions,
      'shadowOnlyRegions': shadowOnlyRegions,
      'deferredRegions': deferredRegions,
      'dirtyRegions': dirtyRegions,
      'dirtyNeededRegions': dirtyNeededRegions,
      'residentFaces': residentFaces,
      'residentTriangles': residentTriangles,
      'lodSteps': lodCounts,
    };
  }
}
