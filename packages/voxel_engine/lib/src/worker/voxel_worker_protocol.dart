import 'dart:typed_data';

import 'package:squadron/squadron.dart';

import '../meshing/voxel_mesher.dart';
import '../core/voxel_model.dart';

/// Manual Squadron protocol. Only primitive lists/maps and owned buffers cross
/// the boundary; domain classes and record keys stay on their respective side.
abstract final class VoxelWorkerCommand {
  /// Command ID for meshing a voxel region.
  static const mesh = 1;

  /// Command ID for clearing a session's cached chunks on a worker.
  static const clear = 2;

  /// Command ID for decoding a raw voxel asset into a [VoxelModel].
  static const decode = 3;

  /// Command ID for querying a worker's diagnostic status counters.
  static const status = 4;

  /// Command ID for running a shooting-visibility raycast scan.
  static const visibilityScan = 5;

  /// Command ID for decoding a compiled `.vxc.gzip` voxel asset and metadata.
  static const decodeCompiled = 6;

  /// Maximum number of chunks cached per session on a worker.
  static const maxCachedChunks = 128;
}

/// Encodes a [ChunkKey] into a three-element `[x, y, z]` list for transport.
List<int> encodeChunkKey(ChunkKey key) => [key.x, key.y, key.z];

/// Decodes a three-element `[x, y, z]` list [value] back into a [ChunkKey].
ChunkKey decodeChunkKey(dynamic value) {
  final key = value as List;
  final integer = Squadron.converter.value<int>();
  return (x: integer(key[0]), y: integer(key[1]), z: integer(key[2]));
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
