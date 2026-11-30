part of 'voxel_mesher.dart';

final class _CompositeScratch {
  static const b = voxelRegionSize + 2;
  final _blocks = Uint32List(b * b * b);
  final faceMask = Uint32List(voxelRegionSize * voxelRegionSize * 4);
  final _rowBits = Uint32List(voxelRegionSize * voxelRegionSize);
  final _coarse = Uint32List(voxelRegionSize * voxelRegionSize * voxelRegionSize);

  // Single 32-bit word per row for the direct 32³ sharp fast path.
  final directOccupiedX = Uint32List(b * b);
  final directOccupiedY = Uint32List(b * b);
  final directOccupiedZ = Uint32List(b * b);
  final directRows = Uint32List(voxelRegionSize);

  final _paddedCoreBits = Uint32List(b * b);
  final _paddedHaloBits = Uint8List(b * b);
  bool _hasPaddedBits = false;

  // Reusable flat output buffers for step-1 rounded meshing (max 32^3 cubes,
  // 1024 cubes per Y slice). Avoids _MeshWriter doubling & tail compaction.
  final _roundedOut = Float32List(voxelRegionSize * voxelRegionSize * voxelRegionSize * 3);
  final _roundedSliceBuf = Float32List(voxelRegionSize * voxelRegionSize * 3);

  void loadBlocksOnly(VoxelMeshJob job, {bool downsample = false}) {
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    _loadBlocks(job, ox, oy, oz);
    if (downsample) _downsampleBlocks(job, job.step, ox, oy, oz);
  }

  void loadRoundedBlocksOnly(VoxelMeshJob job, int step) {
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    _loadRoundedBlocks(job, step, ox, oy, oz);
  }

  void loadDirectBlocks(VoxelMeshJob job) {
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    _loadBlocks(job, ox, oy, oz);
    if (job.step > 1) {
      _downsampleBlocks(job, job.step, ox, oy, oz);
    }
  }

  void buildDirectOccupancy(int nx, int ny, int nz) {
    directOccupiedX.fillRange(0, directOccupiedX.length, 0);
    directOccupiedY.fillRange(0, directOccupiedY.length, 0);
    directOccupiedZ.fillRange(0, directOccupiedZ.length, 0);
    if (_hasPaddedBits) {
      for (var y = 0; y < ny + 2; y++) {
        final iy = y - 1;
        final yBit = iy >= 0 && iy < 32 ? (1 << iy).toUnsigned(32) : 0;
        final rowBase = y * b;
        for (var z = 0; z < nz + 2; z++) {
          final slot = rowBase + z;
          final ox = _paddedCoreBits[slot];
          final halo = _paddedHaloBits[slot];
          if ((ox | halo) == 0) continue;
          directOccupiedX[slot] = ox;
          final iz = z - 1;
          final zBit = iz >= 0 && iz < 32 ? (1 << iz).toUnsigned(32) : 0;
          if (yBit == 0 && zBit == 0) continue;
          if ((halo & 1) != 0) {
            if (yBit != 0) directOccupiedY[z * b] |= yBit;
            if (zBit != 0) directOccupiedZ[y] |= zBit;
          }
          if ((halo & 2) != 0 && nx == voxelRegionSize) {
            if (yBit != 0) directOccupiedY[z * b + voxelRegionSize + 1] |= yBit;
            if (zBit != 0) directOccupiedZ[(voxelRegionSize + 1) * b + y] |= zBit;
          }
          var bits = ox;
          while (bits != 0) {
            final x = ctz32(bits) + 1;
            if (yBit != 0) directOccupiedY[z * b + x] |= yBit;
            if (zBit != 0) directOccupiedZ[x * b + y] |= zBit;
            bits &= bits - 1;
          }
        }
      }
      return;
    }
    for (var y = 0; y < ny + 2; y++) {
      final iy = y - 1;
      final yBit = iy >= 0 && iy < 32 ? (1 << iy).toUnsigned(32) : 0;
      for (var z = 0; z < nz + 2; z++) {
        final iz = z - 1;
        final zBit = iz >= 0 && iz < 32 ? (1 << iz).toUnsigned(32) : 0;
        final row = (y * b + z) * b;
        var ox = 0;
        for (var x = 0; x < nx + 2; x++) {
          if (_blocks[row + x] == 0) continue;
          final ix = x - 1;
          if (ix >= 0 && ix < 32) ox |= 1 << ix;
          if (yBit != 0) directOccupiedY[z * b + x] |= yBit;
          if (zBit != 0) directOccupiedZ[x * b + y] |= zBit;
        }
        directOccupiedX[y * b + z] = ox.toUnsigned(32);
      }
    }
  }

  void _downsampleBlocks(VoxelMeshJob job, int step, int ox, int oy, int oz) {
    _hasPaddedBits = false;
    final n = voxelRegionSize ~/ step;
    for (var y = 0; y < n; y++) {
      for (var z = 0; z < n; z++) {
        for (var x = 0; x < n; x++) {
          var color = 0;
          final xMask = step == 32 ? 0xFFFFFFFF : ((1 << step) - 1) << (x * step);
          for (var dy = 0; dy < step && color == 0; dy++) {
            final sy = y * step + dy;
            for (var dz = 0; dz < step && color == 0; dz++) {
              final sz = z * step + dz;
              final occupied = _rowBits[sz + sy * voxelRegionSize] & xMask;
              if (occupied == 0) continue;
              final firstX = ctz32(occupied);
              color = _blocks[firstX + 1 + (sz + 1) * b + (sy + 1) * b * b];
            }
          }
          _coarse[x + z * n + y * n * n] = color;
        }
      }
    }
    for (var y = 0; y < voxelRegionSize && oy + y < job.height; y++) {
      for (var z = 0; z < voxelRegionSize && oz + z < job.depth; z++) {
        final row = 1 + (z + 1) * b + (y + 1) * b * b;
        final sourceRow = (z ~/ step) * n + (y ~/ step) * n * n;
        final endX = job.width - ox < voxelRegionSize ? job.width - ox : voxelRegionSize;
        for (var x = 0, coarseX = 0; x < endX; x += step, coarseX++) {
          final end = x + step < endX ? x + step : endX;
          _blocks.fillRange(row + x, row + end, _coarse[sourceRow + coarseX]);
        }
      }
    }
  }

  void _loadRoundedBlocks(VoxelMeshJob job, int step, int ox, int oy, int oz) {
    _hasPaddedBits = false;
    _blocks.fillRange(0, _blocks.length, 0);
    for (var y = -step; y <= voxelRegionSize; y += step) {
      for (var z = -step; z <= voxelRegionSize; z += step) {
        for (var x = -step; x <= voxelRegionSize; x += step) {
          var color = 0;
          for (var dy = 0; dy < step && color == 0; dy++) {
            final gy = oy + y + dy;
            if (gy < 0 || gy >= job.height) continue;
            final cy = gy >> 4;
            final localY = (gy & 15) << 8;
            for (var dz = 0; dz < step && color == 0; dz++) {
              final gz = oz + z + dz;
              if (gz < 0 || gz >= job.depth) continue;
              final cz = gz >> 4;
              final localRow = localY | ((gz & 15) << 4);
              var dx = 0;
              while (dx < step && color == 0) {
                final gx = ox + x + dx;
                if (gx >= job.width) break;
                var run = 16 - (gx & 15);
                if (run > step - dx) run = step - dx;
                if (gx >= 0) {
                  if (run > job.width - gx) run = job.width - gx;
                  final chunk = job.chunkAt(gx >> 4, cy, cz);
                  if (chunk != null) {
                    final base = localRow + (gx & 15);
                    for (var i = 0; i < run; i++) {
                      color = chunk.get(base + i);
                      if (color != 0) break;
                    }
                  }
                }
                dx += run;
              }
            }
          }
          if (color == 0) continue;
          final minY = y.clamp(-1, voxelRegionSize);
          final minZ = z.clamp(-1, voxelRegionSize);
          final minX = x.clamp(-1, voxelRegionSize);
          final maxY = (y + step - 1).clamp(-1, voxelRegionSize);
          final maxZ = (z + step - 1).clamp(-1, voxelRegionSize);
          final maxX = (x + step - 1).clamp(-1, voxelRegionSize);
          for (var by = minY; by <= maxY; by++) {
            if (oy + by < 0 || oy + by >= job.height) continue;
            for (var bz = minZ; bz <= maxZ; bz++) {
              if (oz + bz < 0 || oz + bz >= job.depth) continue;
              for (var bx = minX; bx <= maxX; bx++) {
                if (ox + bx < 0 || ox + bx >= job.width) continue;
                _blocks[bx + 1 + (bz + 1) * b + (by + 1) * b * b] = color;
              }
            }
          }
        }
      }
    }
  }

  void _loadBlocks(VoxelMeshJob job, int ox, int oy, int oz) {
    if (job.step > 1) _blocks.fillRange(0, _blocks.length, 0);
    _paddedCoreBits.fillRange(0, _paddedCoreBits.length, 0);
    _paddedHaloBits.fillRange(0, _paddedHaloBits.length, 0);
    _hasPaddedBits = true;
    if (job.step > 1) _rowBits.fillRange(0, _rowBits.length, 0);
    for (var y = -1; y <= voxelRegionSize; y++) {
      final gy = oy + y;
      if (gy < 0 || gy >= job.height) continue;
      final cy = gy >> 4;
      final by = y + 1;
      for (var z = -1; z <= voxelRegionSize; z++) {
        final gz = oz + z;
        if (gz < 0 || gz >= job.depth) continue;
        final cz = gz >> 4;
        final bz = z + 1;
        final slot = by * b + bz;
        final row = slot * b;
        final localRow = ((gz & 15) << 4) | ((gy & 15) << 8);
        final trackOccupancy = job.step > 1 && y >= 0 && y < voxelRegionSize && z >= 0 && z < voxelRegionSize;
        var coreBits = 0;
        var haloBits = 0;
        var x = -1;
        while (x <= voxelRegionSize) {
          final gx = ox + x;
          var length = 16 - (gx & 15);
          if (length > voxelRegionSize + 1 - x) {
            length = voxelRegionSize + 1 - x;
          }
          if (gx >= job.width) break;
          if (gx >= 0) {
            if (length > job.width - gx) length = job.width - gx;
            final chunk = job.chunkAt(gx >> 4, cy, cz);
            if (chunk != null) {
              final localX = gx & 15;
              final source = localRow + localX;
              final occ = chunk.occupancy;
              int runMask;
              if (occ != null) {
                runMask = (occ.cells[localRow >> 5] >>> ((localRow & 31) + localX)) & ((1 << length) - 1);
                var bits = runMask;
                while (bits != 0) {
                  final i = ctz32(bits);
                  _blocks[row + x + 1 + i] = chunk.get(source + i);
                  bits &= bits - 1;
                }
              } else if (chunk.isFullySolid) {
                runMask = (1 << length) - 1;
                for (var i = 0; i < length; i++) {
                  _blocks[row + x + 1 + i] = chunk.get(source + i);
                }
              } else {
                runMask = 0;
                for (var i = 0; i < length; i++) {
                  final color = chunk.get(source + i);
                  if (color != 0) {
                    _blocks[row + x + 1 + i] = color;
                    runMask |= 1 << i;
                  }
                }
              }
              if (runMask != 0) {
                if (x < 0) {
                  haloBits |= runMask & 1;
                } else if (x == voxelRegionSize) {
                  haloBits |= (runMask & 1) << 1;
                } else {
                  coreBits |= runMask << x;
                }
              }
            }
          }
          x += length;
        }
        final unsignedCore = coreBits.toUnsigned(32);
        _paddedCoreBits[slot] = unsignedCore;
        _paddedHaloBits[slot] = haloBits;
        if (trackOccupancy) _rowBits[z + y * voxelRegionSize] = unsignedCore;
      }
    }
  }
}
