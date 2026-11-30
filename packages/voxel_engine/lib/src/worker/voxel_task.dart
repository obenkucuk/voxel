import 'dart:typed_data';

import '../core/voxel_coords.dart';
import '../meshing/voxel_mesh_types.dart';

/// Exception thrown when a [VoxelTask] is canceled or its worker pool terminates.
class VoxelTaskCanceledException implements Exception {
  /// Creates a cancellation exception with an optional [message].
  const VoxelTaskCanceledException([this.message = 'Task canceled']);

  /// Reason the task was canceled.
  final String message;

  @override
  String toString() => 'VoxelTaskCanceledException: $message';
}

/// Cancellable handle for an asynchronous worker task returning [T].
final class VoxelTask<T> {
  /// Creates a [VoxelTask] backed by [_value], [_cancel], and [_isCanceled].
  VoxelTask(this._value, this._cancel, this._isCanceled);

  final Future<T> _value;
  final void Function([String? message]) _cancel;
  final bool Function() _isCanceled;
  bool _canceled = false;

  /// Resolves with the task's result, or fails with [VoxelTaskCanceledException]
  /// if canceled before starting.
  Future<T> get value => _value;

  /// Whether [cancel] was called or the underlying worker task was canceled.
  bool get isCanceled => _canceled || _isCanceled();

  /// Requests cancellation of this task with an optional [message].
  void cancel([String? message]) {
    _canceled = true;
    _cancel(message);
  }
}

/// Captured before the asynchronous pool queue. Every payload is immutable and
/// independent of later board edits, even while both worker threads are busy.
class VoxelWorkerInput {
  /// Creates an immutable worker meshing payload with [job] and chunk [chunks].
  VoxelWorkerInput(this.job, this.chunks);

  /// Meshing parameters and target region metadata.
  final VoxelMeshJob job;

  /// Immutable byte snapshots of the neighborhood chunks required by [job].
  final Map<ChunkKey, Uint8List> chunks;
}

/// Result returned by a background voxel meshing worker.
class VoxelWorkerResult {
  /// Creates a worker result containing [parts], worker [thread] ID, and [stats].
  VoxelWorkerResult(this.parts, this.thread, this.stats);

  /// Emitted mesh parts for the meshed region.
  final List<VoxelMeshPart> parts;

  /// Identifier of the worker thread that produced this result.
  final int thread;

  /// Per-job meshing and transfer telemetry counters.
  final Map<String, Object> stats;
}
