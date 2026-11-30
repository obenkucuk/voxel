import 'dart:typed_data';

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';

/// Side length in voxels of a single meshed voxel region (`32×32×32`).
const voxelRegionSize = 32;

/// Maximum number of quad or instance records emitted in a single [VoxelMeshPart].
const maxQuadsPerPart = 32768;

/// Immutable input snapshot for meshing one `32³` voxel region and its halo.
final class VoxelMeshJob {
  /// Creates a meshing job for [region] using the surrounding [chunks] and
  /// board dimensions ([width], [height], [depth]).
  VoxelMeshJob({
    required this.region,
    required this.chunks,
    required this.width,
    required this.height,
    required this.depth,
    this.step = 1,
    this.renderColors = const {},
    this.rounded = false,
  }) : _baseCx = region.x * 2 - 1,
       _baseCy = region.y * 2 - 1,
       _baseCz = region.z * 2 - 1 {
    if (chunks.isNotEmpty) {
      final grid = List<VoxelChunkReader?>.filled(64, null);
      for (final entry in chunks.entries) {
        final k = entry.key;
        final lx = k.x - _baseCx;
        final ly = k.y - _baseCy;
        final lz = k.z - _baseCz;
        if (lx >= 0 && lx < 4 && ly >= 0 && ly < 4 && lz >= 0 && lz < 4) {
          grid[(ly << 4) | (lz << 2) | lx] = entry.value;
        }
      }
      _neighborhood = grid;
    }
  }

  /// Coordinates of the target `32³` region in region-grid space.
  final ChunkKey region;

  /// Map of `16³` chunk readers covering the region and its boundary halo.
  final Map<ChunkKey, VoxelChunkReader> chunks;
  final int _baseCx, _baseCy, _baseCz;
  List<VoxelChunkReader?>? _neighborhood;

  /// Total voxel model width along the X axis.
  final int width;

  /// Total voxel model height along the Y axis.
  final int height;

  /// Total voxel model depth along the Z axis.
  final int depth;

  /// Level-of-detail sampling stride in voxels (`1` for full detail).
  final int step;

  /// Optional palette overrides mapping stored voxel colors to rendered colors.
  final Map<int, int> renderColors;

  /// Whether to emit rounded cube instances instead of sharp greedy faces.
  final bool rounded;

  /// Whether the region and its full `4³` chunk neighborhood are completely
  /// solid and interior to the board, guaranteeing zero visible geometry.
  bool get isFullyOccluded {
    final ox = region.x * voxelRegionSize;
    final oy = region.y * voxelRegionSize;
    final oz = region.z * voxelRegionSize;
    final grid = _neighborhood;
    if (grid == null ||
        chunks.length != 64 ||
        ox < 16 ||
        oy < 16 ||
        oz < 16 ||
        ox + voxelRegionSize + 16 > width ||
        oy + voxelRegionSize + 16 > height ||
        oz + voxelRegionSize + 16 > depth) {
      return false;
    }
    for (var i = 0; i < 64; i++) {
      if (!(grid[i]?.isFullySolid ?? false)) return false;
    }
    return true;
  }

  /// Returns the chunk reader at chunk coordinates `(cx, cy, cz)`, or `null`
  /// if not present in this job.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelChunkReader? chunkAt(int cx, int cy, int cz) {
    final grid = _neighborhood;
    if (grid != null) {
      final lx = cx - _baseCx;
      final ly = cy - _baseCy;
      final lz = cz - _baseCz;
      if (lx >= 0 && lx < 4 && ly >= 0 && ly < 4 && lz >= 0 && lz < 4) {
        return grid[(ly << 4) | (lz << 2) | lx];
      }
      return null;
    }
    return chunks[(x: cx, y: cy, z: cz)];
  }

  /// Returns the packed voxel color at world coordinates `(x, y, z)`, or `0`
  /// for air or out-of-bounds coordinates.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int colorAt(int x, int y, int z) {
    if (x < 0 || y < 0 || z < 0 || x >= width || y >= height || z >= depth) {
      return 0;
    }
    final grid = _neighborhood;
    if (grid != null) {
      final lx = (x >> 4) - _baseCx;
      final ly = (y >> 4) - _baseCy;
      final lz = (z >> 4) - _baseCz;
      if ((lx | ly | lz) & ~3 == 0) {
        return grid[(ly << 4) | (lz << 2) | lx]?.get(VoxelModel.localIndex(x, y, z)) ?? 0;
      }
    }
    return chunks[VoxelModel.chunkOf(x, y, z)]?.get(VoxelModel.localIndex(x, y, z)) ?? 0;
  }
}

/// Geometry primitive kind encoded in a [VoxelMeshPart].
enum VoxelMeshKind {
  /// Greedy-merged axis-aligned quad faces (12 bytes per face).
  faces,

  /// Instanced beveled/rounded unit cubes (12 bytes per cube).
  roundedCubes,
}

/// Packed GPU instance buffer for a slice or batch of meshed voxel geometry.
class VoxelMeshPart {
  /// Creates a mesh part wrapping packed [records] of the given [kind].
  VoxelMeshPart(this.records, {this.kind = VoxelMeshKind.faces});

  /// Primitive type stored in [records].
  final VoxelMeshKind kind;

  /// Packed 3-float (12-byte) instance records uploaded to the GPU.
  final Float32List records;

  /// Number of packed records in [records].
  int get count => records.length ~/ 3;

  /// Byte size of [records] for GPU buffer allocation and cache accounting.
  int get gpuBytes => records.lengthInBytes;

  /// Total number of polygonal faces represented by this part.
  int get faceCount =>
      count *
      switch (kind) {
        VoxelMeshKind.faces => 1,
        VoxelMeshKind.roundedCubes => 62,
      };

  /// Total number of triangles rendered for this part.
  int get triangleCount =>
      count *
      switch (kind) {
        VoxelMeshKind.faces => 2,
        VoxelMeshKind.roundedCubes => 92,
      };
}
