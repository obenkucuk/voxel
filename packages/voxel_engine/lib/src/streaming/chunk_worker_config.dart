import 'dart:typed_data';

import '../core/voxel_block_table.dart';

/// Stateless per-column terrain generator running on chunk workers.
abstract interface class ChunkGenerator {
  /// Generates block IDs for chunk `([cx], [cz])` in [dimension].
  Uint8List generateIn(int cx, int cz, int dimension);
}

/// Factory creating a [ChunkGenerator] instance per worker.
typedef ChunkGeneratorFactory = ChunkGenerator Function();

/// Isolate-sendable startup configuration for `ChunkWorkerPool`.
final class ChunkWorkerConfig {
  /// Creates a worker configuration with [generator], [table], and [lighting].
  ChunkWorkerConfig({required this.generator, required this.table, this.lighting = true});

  /// Factory invoked inside each worker to construct its [ChunkGenerator].
  final ChunkGeneratorFactory generator;

  /// Block metadata table used by worker meshers.
  final VoxelBlockTable table;

  /// Whether workers compute per-cell sky and block lighting during meshing.
  final bool lighting;
}
