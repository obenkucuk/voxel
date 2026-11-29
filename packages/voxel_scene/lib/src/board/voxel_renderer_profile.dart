import 'package:voxel_engine/core.dart';

import 'voxel_region_heap.dart';

/// Preparation and frame-upload profiling counters for `VoxelRenderer`.
final class VoxelRendererProfile {
  /// Creates a profiling counter set initialized to the current timestamp.
  VoxelRendererProfile() : startMicros = preparationNowMicros();

  /// Start timestamp in microseconds when profiling began.
  final int startMicros;

  /// Cumulative CPU time spent syncing regions, in microseconds.
  int regionSyncMicros = 0;

  /// Cumulative CPU time spent building worker mesh jobs, in microseconds.
  int jobSetupMicros = 0;

  /// Cumulative wall-clock round-trip time for worker mesh jobs, in microseconds.
  int jobWallMicros = 0;

  /// Cumulative queue wait time before uploads start, in microseconds.
  int uploadWaitMicros = 0;

  /// Cumulative wait time between sliced upload frames, in microseconds.
  int uploadSliceWaitMicros = 0;

  /// Cumulative CPU time spent creating GPU geometry during uploads, in microseconds.
  int uploadCpuMicros = 0;

  /// Total number of mesh jobs dispatched to the worker.
  int dispatches = 0;

  /// Total number of frame upload slices executed.
  int uploadSlices = 0;

  /// Number of upload slices that completed without uploading additional parts.
  int emptyCompletions = 0;

  /// Timestamp in microseconds of the most recent committed region mesh.
  int lastCommitMicros = 0;

  /// Exports the collected preparation counters as a telemetry map.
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
