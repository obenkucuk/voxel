import 'dart:typed_data';

import '../core/voxel_block_table.dart';

/// Stateless per-column terrain generator running on chunk workers.
abstract interface class ChunkGenerator {
  Uint8List generateIn(int cx, int cz, int dimension);
}

/// Factory creating a [ChunkGenerator] instance per worker.
typedef ChunkGeneratorFactory = ChunkGenerator Function();

/// Isolate-sendable startup configuration for `ChunkWorkerPool`.
final class ChunkWorkerConfig {
  ChunkWorkerConfig({required this.generator, required this.table, this.lighting = true});

  final ChunkGeneratorFactory generator;
  final VoxelBlockTable table;
  final bool lighting;
}
