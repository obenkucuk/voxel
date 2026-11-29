import 'dart:typed_data';

import '../core/voxel_model.dart';

const voxelRegionSize = 32;
const maxQuadsPerPart = 32768;

class VoxelMeshJob {
  VoxelMeshJob({
    required this.region,
    required this.chunks,
    required this.width,
    required this.height,
    required this.depth,
    this.step = 1,
    this.renderColors = const {},
    this.rounded = false,
    this.seamBackingEnabled = true,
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
  final ChunkKey region;
  final Map<ChunkKey, VoxelChunkReader> chunks;
  final int _baseCx, _baseCy, _baseCz;
  List<VoxelChunkReader?>? _neighborhood;
  final int width, height, depth;
  final int step;
  final Map<int, int> renderColors;
  final bool rounded, seamBackingEnabled;

  // A complete 4³ chunk neighborhood covers the region and every rounded
  // sample up to step 16. Check its keys and board bounds too: supplied chunks
  // outside the board are still air according to colorAt.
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

/// One xyz/normal, extents and RGB record per greedy face: 12 bytes.
/// The vertex shader expands a shared quad without per-vertex duplicates.
enum VoxelMeshKind { faces, roundedCubes, backingFaces, backingCaps }

class VoxelMeshPart {
  VoxelMeshPart(this.records, {this.kind = VoxelMeshKind.faces});
  final VoxelMeshKind kind;
  final Float32List records;
  int get count => records.length ~/ 3;
  int get gpuBytes => records.lengthInBytes;
  int get faceCount =>
      count *
      switch (kind) {
        VoxelMeshKind.faces || VoxelMeshKind.backingFaces || VoxelMeshKind.backingCaps => 1,
        VoxelMeshKind.roundedCubes => 62,
      };
  int get triangleCount =>
      count *
      switch (kind) {
        VoxelMeshKind.faces || VoxelMeshKind.backingFaces => 2,
        VoxelMeshKind.roundedCubes => 92,
        VoxelMeshKind.backingCaps => 1,
      };
}
