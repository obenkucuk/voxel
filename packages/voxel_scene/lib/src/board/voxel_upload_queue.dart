import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

import 'voxel_geometry.dart';
import 'voxel_region_heap.dart';
import 'voxel_renderer_config.dart';
import 'voxel_renderer_profile.dart';

/// Budgeted GPU upload queue and backpressure controller for `VoxelRenderer`.
final class VoxelUploadQueue {
  /// Creates an upload queue using [geometry], [config], and [profile].
  VoxelUploadQueue({required this.geometry, required this.config, required this.profile});

  /// The voxel geometry factory used to allocate and release GPU buffers.
  final VoxelGeometry geometry;

  /// The renderer configuration controlling upload budgets and byte ceilings.
  final VoxelRendererConfig config;

  /// Profiling counters updated during upload slicing and commits.
  final VoxelRendererProfile profile;

  final ListQueue<VoxelUpload> _uploads = ListQueue<VoxelUpload>();

  /// Total GPU bytes across all currently queued uploads.
  int pendingBytes = 0;

  /// Peak value reached by [pendingBytes].
  int peakPendingBytes = 0;

  /// Peak number of simultaneous uploads held in the queue.
  int peakReadyMeshes = 0;

  /// Number of uploads rejected due to ready-mesh backpressure.
  int backpressureDrops = 0;

  /// Peak resident plus in-progress uploaded mesh bytes observed.
  int peakMeshBytes = 0;

  /// Whether the queue is currently applying backpressure to job dispatch.
  bool backpressured = false;
  double? _uploadUsPerByte;

  /// Whether there are no staged uploads waiting in the queue.
  bool get isEmpty => _uploads.isEmpty;

  /// The number of staged uploads currently in the queue.
  int get length => _uploads.length;

  /// The currently queued [VoxelUpload] entries in FIFO order.
  Iterable<VoxelUpload> get entries => _uploads;

  /// Net byte delta of all queued uploads relative to their currently resident regions.
  int get pendingDeltaBytes => _uploads.fold<int>(0, (n, ready) => n + ready.bytes - ready.region.bytes);

  /// Highest LOD step among queued uploads for [region], or 0 if none are queued.
  int maxStepFor(VoxelRegion region) {
    var step = 0;
    for (final upload in _uploads) {
      if (identical(upload.region, region)) step = math.max(step, upload.step);
    }
    return step;
  }

  /// Removes a single upload, releasing its staging node if not yet attached.
  void remove(VoxelUpload upload, {bool retry = false, void Function(VoxelRegion)? onRetry}) {
    _uploads.remove(upload);
    if (!identical(upload.region.node, upload.node)) {
      geometry.releaseNode(upload.node);
    }
    pendingBytes -= upload.bytes;
    backpressured = false;
    upload.region.inFlight = false;
    upload.region.inFlightStep = 0;
    if (retry) onRetry?.call(upload.region);
  }

  /// Drops queued uploads whose region was removed, invalidated, or became unneeded.
  void pruneStale({
    required bool Function(VoxelUpload upload) isValid,
    void Function(VoxelUpload upload)? onStale,
    required void Function(VoxelRegion region) onRetry,
  }) {
    if (_uploads.isEmpty) return;
    List<VoxelUpload>? stale;
    for (final upload in _uploads) {
      if (!isValid(upload)) (stale ??= <VoxelUpload>[]).add(upload);
    }
    if (stale == null) return;
    for (final upload in stale) {
      onStale?.call(upload);
      remove(upload, retry: true, onRetry: onRetry);
    }
  }

  /// Attempts to enqueue [upload] under the ready-mesh byte ceiling.
  /// Returns `false` if backpressure rejected the upload.
  bool tryEnqueue(VoxelUpload upload) {
    if (_uploads.isNotEmpty && pendingBytes + upload.bytes > config.readyMeshBudgetBytes) {
      backpressureDrops++;
      backpressured = true;
      return false;
    }
    _uploads.add(upload);
    pendingBytes += upload.bytes;
    peakPendingBytes = math.max(peakPendingBytes, pendingBytes);
    peakReadyMeshes = math.max(peakReadyMeshes, _uploads.length);
    return true;
  }

  /// Uploads queued mesh parts within `config.uploadBudgetMicros`, committing
  /// completed region nodes to the scene graph.
  void drain({
    required bool Function() isFailed,
    required bool Function(VoxelUpload upload) isValid,
    void Function(VoxelUpload upload)? onStale,
    required bool Function(VoxelUpload upload) admit,
    required int Function() residentBytes,
    required Node Function(VoxelMeshPart part) buildPartNode,
    required void Function(VoxelUpload upload) commitRegion,
    required void Function(VoxelRegion region) onRetry,
  }) {
    if (_uploads.isEmpty) return;
    final watch = Stopwatch()..start();
    var uploadedThisSlice = 0;
    try {
      while (_uploads.isNotEmpty && !isFailed()) {
        final upload = _uploads.first;
        if (!isValid(upload)) {
          onStale?.call(upload);
          remove(upload, retry: true, onRetry: onRetry);
          continue;
        }
        final now = preparationNowMicros();
        if (!upload.started) {
          if (!admit(upload)) {
            remove(upload, retry: true, onRetry: onRetry);
            return;
          }
          profile.uploadWaitMicros += now - upload.queuedAt;
          upload.started = true;
        } else {
          profile.uploadSliceWaitMicros += now - upload.lastYield;
          if (upload.nextPart == upload.parts.length) {
            profile.emptyCompletions++;
          }
        }
        profile.uploadSlices++;
        while (upload.nextPart < upload.parts.length) {
          final part = upload.parts[upload.nextPart];
          if (uploadedThisSlice > 0 &&
              _uploadUsPerByte != null &&
              watch.elapsedMicroseconds + part.gpuBytes * _uploadUsPerByte! > config.uploadBudgetMicros) {
            upload.lastYield = preparationNowMicros();
            return;
          }
          upload.nextPart++;
          final partStart = watch.elapsedMicroseconds;
          upload.node.add(buildPartNode(part));
          final partMicros = watch.elapsedMicroseconds - partStart;
          if (part.gpuBytes > 0 && partMicros > 0) {
            final sample = partMicros / part.gpuBytes;
            final prev = _uploadUsPerByte;
            _uploadUsPerByte = prev == null ? sample : prev * 0.75 + sample * 0.25;
          }
          uploadedThisSlice++;
          upload.uploadedBytes += part.gpuBytes;
          peakMeshBytes = math.max(peakMeshBytes, residentBytes() + upload.uploadedBytes);
          if (watch.elapsedMicroseconds >= config.uploadBudgetMicros && upload.nextPart < upload.parts.length) {
            upload.lastYield = preparationNowMicros();
            return;
          }
        }
        final key = upload.region.key;
        upload.node.position = vm.Vector3(key.x * 32.0, key.y * 32.0, key.z * 32.0);
        commitRegion(upload);
        remove(upload, retry: upload.region.dirty, onRetry: onRetry);
        profile.lastCommitMicros = preparationNowMicros();
        if (watch.elapsedMicroseconds >= config.uploadBudgetMicros) {
          return;
        }
      }
    } finally {
      profile.uploadCpuMicros += voxelPreparationProfiling ? watch.elapsedMicroseconds : 0;
    }
  }

  /// Releases all staged upload nodes and clears pending accounting.
  void dispose() {
    for (final upload in _uploads) {
      if (!identical(upload.region.node, upload.node)) {
        geometry.releaseNode(upload.node);
      }
    }
    _uploads.clear();
    pendingBytes = 0;
    backpressured = false;
  }
}
