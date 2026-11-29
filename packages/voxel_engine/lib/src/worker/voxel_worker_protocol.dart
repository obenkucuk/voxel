import 'dart:typed_data';

import 'package:squadron/squadron.dart';

import '../meshing/voxel_mesher.dart';
import '../core/voxel_model.dart';

/// Manual Squadron protocol. Only primitive lists/maps and owned buffers cross
/// the boundary; domain classes and record keys stay on their respective side.
abstract final class VoxelWorkerCommand {
  static const mesh = 1, clear = 2, decode = 3, status = 4, visibilityScan = 5, decodeCompiled = 6;
  static const maxCachedChunks = 128;
}

List<int> encodeChunkKey(ChunkKey key) => [key.x, key.y, key.z];
ChunkKey decodeChunkKey(dynamic value) {
  final key = value as List;
  final integer = Squadron.converter.value<int>();
  return (x: integer(key[0]), y: integer(key[1]), z: integer(key[2]));
}

/// Captured before the asynchronous pool queue. Every payload is immutable and
/// independent of later board edits, even while both worker threads are busy.
class VoxelWorkerInput {
  VoxelWorkerInput(this.job, this.chunks);
  final VoxelMeshJob job;
  final Map<ChunkKey, Uint8List> chunks;
}

class VoxelWorkerResult {
  VoxelWorkerResult(this.parts, this.thread, this.stats);
  final List<VoxelMeshPart> parts;
  final int thread;
  final Map<String, Object> stats;
}
