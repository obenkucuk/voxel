import 'dart:async';

import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/worker.dart';

import 'voxel_region_heap.dart';
import 'voxel_renderer_config.dart';
import 'voxel_renderer_profile.dart';
import 'voxel_upload_queue.dart';

/// Schedules mesh jobs onto [VoxelWorker] with concurrency caps, edit
/// coalescing, stale-job discard tracking, and backpressure awareness.
final class VoxelMeshDispatcher {
  /// Creates a mesh dispatcher for scheduling region jobs on [worker].
  VoxelMeshDispatcher({
    required this.model,
    required this.worker,
    required this.renderColors,
    required this.editCoalesceInterval,
    required this.config,
    required this.profile,
    required this.queue,
    required this.uploads,
    required this.clock,
  });

  /// The voxel model providing region chunk data.
  final VoxelModel model;

  /// The worker isolate that builds voxel meshes.
  final VoxelWorker worker;

  /// The palette mapping voxel material IDs to packed render colors.
  final Map<int, int> renderColors;

  /// Minimum interval between consecutive dispatches for recently edited regions.
  final Duration editCoalesceInterval;

  /// The renderer configuration controlling dispatch and upload limits.
  final VoxelRendererConfig config;

  /// Profiling counters updated during job setup and completion.
  final VoxelRendererProfile profile;

  /// Priority queue of dirty regions awaiting meshing.
  final VoxelRegionHeap queue;

  /// Queue of completed mesh uploads waiting for GPU commit.
  final VoxelUploadQueue uploads;

  /// Monotonic clock used for edit coalescing timestamps.
  final Stopwatch clock;

  /// Whether the dispatcher is in initial parallel preparation mode.
  bool preparing = false;

  /// The highest worker concurrency level enabled for this session.
  int peakConcurrency = 1;

  /// The number of mesh jobs currently executing on [worker].
  int inFlightJobs = 0;

  /// The cumulative number of completed jobs discarded as stale.
  int discardedJobs = 0;

  /// Whether at least one mesh job is currently in flight.
  bool get busy => inFlightJobs > 0;

  /// The maximum number of concurrent worker jobs allowed.
  int get concurrency => preparing ? 2 : 1;

  /// The maximum number of ready and in-flight meshes permitted.
  int get readyMeshLimit => preparing ? config.maxPreparationMeshes : config.maxReadyMeshes;

  /// Enables initial parallel preparation when the model has enough regions.
  void initPreparation(int regionCount, {required bool parallelPreparation}) {
    preparing = parallelPreparation && regionCount >= 16;
    peakConcurrency = preparing ? 2 : 1;
  }

  /// Dispatches ready regions from [queue] up to [concurrency] and upload limits.
  void dispatchNext({
    required bool Function() isStopped,
    required bool Function() canDispatch,
    required bool Function(VoxelRegion region) isActiveRegion,
    required bool Function() isRounded,
    required void Function() onBeforeDispatch,
    bool Function(VoxelRegion region, int revision, int formatEpoch, int step)? canAcceptResult,
    void Function(VoxelRegion region, int revision, int formatEpoch, int step)? onStaleDiscard,
    required bool Function(VoxelUpload upload) isValidUpload,
    required bool Function(VoxelUpload upload) admitUpload,
    required void Function(VoxelRegion region) onRetryRegion,
    required void Function() onWorkAvailable,
    required void Function(Object error) onWorkerError,
  }) {
    List<VoxelRegion>? deferred;
    try {
      while (true) {
        if (isStopped() ||
            inFlightJobs >= concurrency ||
            uploads.backpressured ||
            !canDispatch() ||
            uploads.length + inFlightJobs >= readyMeshLimit ||
            uploads.pendingBytes >= config.readyMeshBudgetBytes) {
          return;
        }
        final nowMicros = clock.elapsedMicroseconds;
        VoxelRegion? candidate;
        while ((candidate = queue.pop()) != null) {
          final region = candidate!;
          if (!isActiveRegion(region) || !region.dirty || !region.needed) {
            continue;
          }
          final coalesceMicros = editCoalesceInterval.inMicroseconds;
          if (coalesceMicros > 0 &&
              !preparing &&
              region.renderedStep > 0 &&
              region.step == region.renderedStep &&
              region.lastDispatchedMicros > 0 &&
              nowMicros - region.lastDispatchedMicros < coalesceMicros) {
            (deferred ??= <VoxelRegion>[]).add(region);
            continue;
          }
          break;
        }
        final region = candidate;
        if (region == null) return;

        onBeforeDispatch();
        inFlightJobs++;
        region.inFlight = true;
        region.lastDispatchedMicros = nowMicros;
        final revision = region.revision, formatEpoch = region.formatEpoch, step = region.step;
        region.inFlightStep = step;
        final setupStart = preparationNowMicros();
        final job = VoxelMeshJob(
          region: region.key,
          chunks: model.regionChunks(region.key, voxelRegionSize),
          width: model.width,
          height: model.height,
          depth: model.depth,
          step: step,
          renderColors: renderColors,
          rounded: isRounded(),
        );
        profile.jobSetupMicros += preparationNowMicros() - setupStart;
        profile.dispatches++;
        final roundTripStart = preparationNowMicros();
        unawaited(
          worker
              .mesh(job)
              .then<void>(
                (parts) {
                  profile.jobWallMicros += preparationNowMicros() - roundTripStart;
                  inFlightJobs--;
                  if (isStopped()) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    return;
                  }
                  final accepted =
                      canAcceptResult?.call(region, revision, formatEpoch, step) ??
                      (isActiveRegion(region) && region.revision == revision && region.needed);
                  if (!accepted) {
                    onStaleDiscard?.call(region, revision, formatEpoch, step);
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    discardedJobs++;
                    if (isActiveRegion(region) && region.needed) {
                      queue.put(region);
                    }
                    dispatchNext(
                      isStopped: isStopped,
                      canDispatch: canDispatch,
                      isActiveRegion: isActiveRegion,
                      isRounded: isRounded,
                      onBeforeDispatch: onBeforeDispatch,
                      canAcceptResult: canAcceptResult,
                      onStaleDiscard: onStaleDiscard,
                      isValidUpload: isValidUpload,
                      admitUpload: admitUpload,
                      onRetryRegion: onRetryRegion,
                      onWorkAvailable: onWorkAvailable,
                      onWorkerError: onWorkerError,
                    );
                    onWorkAvailable();
                    return;
                  }
                  final bytes = parts.fold<int>(0, (sum, part) => sum + part.gpuBytes);
                  final upload = VoxelUpload(
                    region,
                    revision,
                    step,
                    parts,
                    bytes,
                    preparationNowMicros(),
                    formatEpoch: formatEpoch,
                  );
                  uploads.pruneStale(
                    isValid: isValidUpload,
                    onStale: onStaleDiscard == null
                        ? null
                        : (stale) => onStaleDiscard(stale.region, stale.revision, stale.formatEpoch, stale.step),
                    onRetry: onRetryRegion,
                  );
                  if (!admitUpload(upload)) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    queue.put(region);
                    onWorkAvailable();
                    return;
                  }
                  if (!uploads.tryEnqueue(upload)) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    queue.put(region);
                    onWorkAvailable();
                    return;
                  }
                  dispatchNext(
                    isStopped: isStopped,
                    canDispatch: canDispatch,
                    isActiveRegion: isActiveRegion,
                    isRounded: isRounded,
                    onBeforeDispatch: onBeforeDispatch,
                    canAcceptResult: canAcceptResult,
                    onStaleDiscard: onStaleDiscard,
                    isValidUpload: isValidUpload,
                    admitUpload: admitUpload,
                    onRetryRegion: onRetryRegion,
                    onWorkAvailable: onWorkAvailable,
                    onWorkerError: onWorkerError,
                  );
                  onWorkAvailable();
                },
                onError: (Object error, StackTrace stack) {
                  inFlightJobs--;
                  region.inFlight = false;
                  region.inFlightStep = 0;
                  onWorkerError(error);
                },
              ),
        );
      }
    } finally {
      if (deferred != null) {
        for (final region in deferred) {
          if (isActiveRegion(region) && region.dirty && region.needed && !region.inFlight) {
            queue.put(region);
          }
        }
      }
    }
  }
}
