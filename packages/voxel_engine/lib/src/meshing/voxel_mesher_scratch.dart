part of 'voxel_mesher.dart';

/// Zero-cost wrapper for packed `(u, v, span)` backing strip coordinates
/// (7 bits each: `u | (v << 7) | (span << 14)`).
extension type const _PackedCapCoord(int raw) {
  factory _PackedCapCoord.pack(int u, int v, int span) => _PackedCapCoord(u | (v << 7) | (span << 14));

  int get u => raw & 127;
  int get v => (raw >> 7) & 127;
  int get span => (raw >> 14) & 127;
}

class _CompositeScratch {
  static const b = voxelRegionSize + 2, s = voxelRegionSize * 2 + 2;
  final _blocks = Uint32List(b * b * b);
  final faceMask = Uint32List(voxelRegionSize * voxelRegionSize * 4);
  final _rowBits = Uint32List(voxelRegionSize * voxelRegionSize);
  final _coarse = Uint32List(voxelRegionSize * voxelRegionSize * voxelRegionSize);
  final _x = Uint32List(s * b * b);
  final _xy = Uint32List(s * s * b);
  final _xyz = Uint32List(s * s * s);
  _RegionMeshCache? _expandedOwner;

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

  void loadBackingBlocks(VoxelMeshJob job) {
    _expandedOwner = null;
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    final step = job.step.clamp(1, 16);
    if (step > 1) {
      _loadRoundedBlocks(job, step, ox, oy, oz);
    } else {
      _loadBlocks(job, ox, oy, oz);
    }
  }

  Uint32List _stripIndices = Uint32List(0);
  final _stripGroups = <_BackingStripGroup>[];

  List<_BackingStripGroup> beginBackingStrips() {
    _stripIndices.fillRange(0, _stripIndices.length, 0);
    _stripGroups.clear();
    return _stripGroups;
  }

  void addBackingStrip(int kind, BackingStrip strip, int u, int v, int span) {
    // Transverse coordinates are odd joint spans, so only 32x32 locations
    // exist per immutable strip kind. Preserve first-seen group order.
    final slot = kind * 1024 + (u >> 1) * 32 + (v >> 1);
    if (slot >= _stripIndices.length) {
      _stripIndices = Uint32List((kind + 1) * 1024)..setRange(0, _stripIndices.length, _stripIndices);
    }
    var index = _stripIndices[slot];
    if (index == 0) {
      _stripGroups.add(_BackingStripGroup(strip, u, v));
      index = _stripGroups.length;
      _stripIndices[slot] = index;
    }
    final group = _stripGroups[index - 1];
    if (span < 32) {
      final bit = 1 << span;
      assert(group.low & bit == 0, 'Each strip span has one owning junction.');
      group.low = (group.low | bit).toUnsigned(32);
    } else {
      final bit = 1 << (span - 32);
      assert(group.high & bit == 0, 'Each strip span has one owning junction.');
      group.high = (group.high | bit).toUnsigned(32);
    }
  }

  // Two 32-bit words cover the 64 interior spans, including sign bit 31
  // safely on both native and JavaScript runtimes. Rows retain axis halos.
  final occupiedX = Uint32List(s * s * 2);
  final occupiedY = Uint32List(s * s * 2);
  final occupiedZ = Uint32List(s * s * 2);
  final faceRows = Uint32List(voxelRegionSize * 4);

  // Single 32-bit word per row for the direct 32³ sharp-unjointed fast path.
  final directOccupiedX = Uint32List(b * b);
  final directOccupiedY = Uint32List(b * b);
  final directOccupiedZ = Uint32List(b * b);
  final directRows = Uint32List(voxelRegionSize);

  // 1-bit separable expansion buffers for single-color backingFaces (~41 KB).
  final _bitX0 = Uint32List(b * b);
  final _bitX1 = Uint32List(b * b);
  final _bitXH = Uint8List(b * b);
  final _bitXY0 = Uint32List(s * b);
  final _bitXY1 = Uint32List(s * b);
  final _bitXYH = Uint8List(s * b);
  final _paddedCoreBits = Uint32List(b * b);
  final _paddedHaloBits = Uint8List(b * b);
  bool _hasPaddedBits = false;

  static int _spread16(int x) {
    x = (x | (x << 8)) & 0x00FF00FF;
    x = (x | (x << 4)) & 0x0F0F0F0F;
    x = (x | (x << 2)) & 0x33333333;
    x = (x | (x << 1)) & 0x55555555;
    return x;
  }

  /// Loads source blocks (matching `expand(roundedBacking: true)`) and builds
  /// `occupiedX/Y/Z` directly via 1-bit separable bitwise expansion without
  /// touching the 66³ `_x`/`_xy`/`_xyz` color buffers.
  void buildBackingOccupancy(VoxelMeshJob job, int nx, int ny, int nz, {bool blocksLoaded = false}) {
    _expandedOwner = null;
    final step = job.step.clamp(1, 16);
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    if (step > 1) {
      _loadRoundedBlocks(job, step, ox, oy, oz);
    } else if (!blocksLoaded) {
      _loadBlocks(job, ox, oy, oz);
    }

    // 1. X-pass: pack each 34-cell row into (ex0, ex1) + 2 halo bits.
    final useCachedBits = _hasPaddedBits;
    for (var by = 0; by < b; by++) {
      final yBase = by * b * b;
      final rowBase = by * b;
      for (var bz = 0; bz < b; bz++) {
        final slot = rowBase + bz;
        final int core;
        final int b0;
        final int b33;
        if (useCachedBits) {
          core = _paddedCoreBits[slot];
          final halo = _paddedHaloBits[slot];
          b0 = halo & 1;
          b33 = (halo >> 1) & 1;
        } else {
          final src = yBase + bz * b;
          var mask = 0;
          for (var x = 0; x < voxelRegionSize; x++) {
            if (_blocks[src + 1 + x] != 0) mask |= 1 << x;
          }
          core = mask.toUnsigned(32);
          b0 = _blocks[src] != 0 ? 1 : 0;
          b33 = _blocks[src + voxelRegionSize + 1] != 0 ? 1 : 0;
        }
        if (core == 0) {
          _bitX0[slot] = 0;
          _bitX1[slot] = 0;
          _bitXH[slot] = b33 << 1;
          continue;
        }
        final joints = (core & ((core >>> 1) | (b33 << 31))).toUnsigned(32);
        _bitX0[slot] = (_spread16(core & 0xFFFF) | (_spread16(joints & 0xFFFF) << 1)).toUnsigned(32);
        _bitX1[slot] = (_spread16(core >>> 16) | (_spread16(joints >>> 16) << 1)).toUnsigned(32);
        _bitXH[slot] = (b0 & (core & 1)) | (b33 << 1);
      }
    }

    // 2. Y-pass: expand 34 -> 66 along Y using word-level bitwise AND.
    for (var sy = 0; sy < ny + 2; sy++) {
      final qy = sy - 1;
      final by = (qy + 2) >> 1;
      final dstRow = sy * b;
      final src0 = by * b;
      if (qy.isEven) {
        for (var bz = 0; bz < b; bz++) {
          _bitXY0[dstRow + bz] = _bitX0[src0 + bz];
          _bitXY1[dstRow + bz] = _bitX1[src0 + bz];
          _bitXYH[dstRow + bz] = _bitXH[src0 + bz];
        }
      } else {
        final src1 = (by + 1) * b;
        for (var bz = 0; bz < b; bz++) {
          _bitXY0[dstRow + bz] = _bitX0[src0 + bz] & _bitX0[src1 + bz];
          _bitXY1[dstRow + bz] = _bitX1[src0 + bz] & _bitX1[src1 + bz];
          _bitXYH[dstRow + bz] = _bitXH[src0 + bz] & _bitXH[src1 + bz];
        }
      }
    }

    // 3. Z-pass: expand 34 -> 66 along Z and populate occupiedX/Y/Z directly.
    occupiedX.fillRange(0, occupiedX.length, 0);
    occupiedY.fillRange(0, occupiedY.length, 0);
    occupiedZ.fillRange(0, occupiedZ.length, 0);
    for (var sy = 0; sy < ny + 2; sy++) {
      final iy = sy - 1;
      final yWord = iy >> 5;
      final yBit = iy >= 0 && iy < 64 ? (1 << (iy & 31)).toUnsigned(32) : 0;
      final xyRow = sy * b;
      for (var sz = 0; sz < nz + 2; sz++) {
        final iz = sz - 1;
        final bz = (iz + 2) >> 1;
        final int w0, w1, wh;
        if (iz.isEven) {
          w0 = _bitXY0[xyRow + bz];
          w1 = _bitXY1[xyRow + bz];
          wh = _bitXYH[xyRow + bz];
        } else {
          w0 = _bitXY0[xyRow + bz] & _bitXY0[xyRow + bz + 1];
          w1 = _bitXY1[xyRow + bz] & _bitXY1[xyRow + bz + 1];
          wh = _bitXYH[xyRow + bz] & _bitXYH[xyRow + bz + 1];
        }
        if ((w0 | w1 | wh) == 0) continue;
        final oxSlot = (sy * s + sz) * 2;
        occupiedX[oxSlot] = w0;
        occupiedX[oxSlot + 1] = w1;
        final zWord = iz >> 5;
        final zBit = iz >= 0 && iz < 64 ? (1 << (iz & 31)).toUnsigned(32) : 0;
        if (yBit == 0 && zBit == 0) continue;
        if ((wh & 1) != 0) {
          if (yBit != 0) occupiedY[sz * s * 2 + yWord] |= yBit;
          if (zBit != 0) occupiedZ[sy * 2 + zWord] |= zBit;
        }
        if ((wh & 2) != 0 && nx == 64) {
          if (yBit != 0) occupiedY[(sz * s + 65) * 2 + yWord] |= yBit;
          if (zBit != 0) occupiedZ[(65 * s + sy) * 2 + zWord] |= zBit;
        }
        var bits = w0;
        while (bits != 0) {
          final x = _ctz32(bits) + 1;
          if (yBit != 0) occupiedY[(sz * s + x) * 2 + yWord] |= yBit;
          if (zBit != 0) occupiedZ[(x * s + sy) * 2 + zWord] |= zBit;
          bits &= bits - 1;
        }
        bits = w1;
        while (bits != 0) {
          final x = _ctz32(bits) + 33;
          if (yBit != 0) occupiedY[(sz * s + x) * 2 + yWord] |= yBit;
          if (zBit != 0) occupiedZ[(x * s + sy) * 2 + zWord] |= zBit;
          bits &= bits - 1;
        }
      }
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
            final x = _ctz32(bits) + 1;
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

  /// Loads source blocks (and coarse downsampling when `job.step > 1`) into
  /// `_blocks` without running the 66³ separable joint expansion.
  void loadDirectBlocks(VoxelMeshJob job) {
    _expandedOwner = null;
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    _loadBlocks(job, ox, oy, oz);
    if (job.step > 1) {
      _downsampleBlocks(job, job.step, ox, oy, oz);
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
          // One 32-bit row test replaces the inner dx scan, preserving
          // the original Y/Z/X first-solid color selection exactly.
          for (var dy = 0; dy < step && color == 0; dy++) {
            final sy = y * step + dy;
            for (var dz = 0; dz < step && color == 0; dz++) {
              final sz = z * step + dz;
              final occupied = _rowBits[sz + sy * voxelRegionSize] & xMask;
              if (occupied == 0) continue;
              final firstX = _ctz32(occupied);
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

  /// Updates only the 3×3×3 expanded subcells affected by [changedBlockIndices]
  /// when `_xyz` already holds the previous expanded grid for [owner].
  Uint32List expandIncremental(_RegionMeshCache owner, List<int> changedBlockIndices) {
    assert(identical(_expandedOwner, owner));
    for (final index in changedBlockIndices) {
      final x = index % b - 1;
      final z = (index ~/ b) % b - 1;
      final y = index ~/ (b * b) - 1;
      final minQy = (y * 2 - 1).clamp(-1, voxelRegionSize * 2);
      final maxQy = (y * 2 + 1).clamp(-1, voxelRegionSize * 2);
      final minQz = (z * 2 - 1).clamp(-1, voxelRegionSize * 2);
      final maxQz = (z * 2 + 1).clamp(-1, voxelRegionSize * 2);
      final minQx = (x * 2 - 1).clamp(-1, voxelRegionSize * 2);
      final maxQx = (x * 2 + 1).clamp(-1, voxelRegionSize * 2);
      for (var qy = minQy; qy <= maxQy; qy++) {
        final by = (qy + 2) >> 1;
        final dyMax = qy & 1;
        final ySlice = (qy + 1) * s * s;
        for (var qz = minQz; qz <= maxQz; qz++) {
          final bz = (qz + 2) >> 1;
          final dzMax = qz & 1;
          final zRow = ySlice + (qz + 1) * s;
          for (var qx = minQx; qx <= maxQx; qx++) {
            final bx = (qx + 2) >> 1;
            final dxMax = qx & 1;
            final baseIndex = bx + bz * b + by * b * b;
            final baseColor = _blocks[baseIndex];
            var result = baseColor;
            if (result != 0 && (dxMax | dyMax | dzMax) != 0) {
              check:
              for (var dy = 0; dy <= dyMax; dy++) {
                final yOff = baseIndex + dy * b * b;
                for (var dz = 0; dz <= dzMax; dz++) {
                  final zOff = yOff + dz * b;
                  for (var dx = 0; dx <= dxMax; dx++) {
                    if (_blocks[zOff + dx] == 0) {
                      result = 0;
                      break check;
                    }
                  }
                }
              }
            }
            _xyz[zRow + qx + 1] = result;
          }
        }
      }
    }
    return _xyz;
  }

  Uint32List expand(
    VoxelMeshJob job, {
    bool roundedBacking = false,
    bool blocksLoaded = false,
    _RegionMeshCache? owner,
    bool buildOccupancy = false,
    int nx = voxelRegionSize * 2,
    int ny = voxelRegionSize * 2,
    int nz = voxelRegionSize * 2,
  }) {
    final step = roundedBacking ? job.step.clamp(1, 16) : job.step;
    final ox = job.region.x * voxelRegionSize;
    final oy = job.region.y * voxelRegionSize;
    final oz = job.region.z * voxelRegionSize;
    if (!blocksLoaded) _loadBlocks(job, ox, oy, oz);
    // Full detail already has the exact core and halo. At coarser levels keep
    // the existing first-solid sampling order and clip replication to the board.
    if (roundedBacking && step > 1) {
      _loadRoundedBlocks(job, step, ox, oy, oz);
    } else if (!blocksLoaded && step > 1) {
      _downsampleBlocks(job, step, ox, oy, oz);
    }
    // Separable expansion: an odd span is filled iff both adjacent spans
    // are solid. Carry the lower source cube's color as a merge key through
    // joints; the material identifies the real joint span independently.
    // This avoids splitting coplanar geometry solely for its mortar color.
    // Applying the same rule along X/Y/Z also closes shared joint
    // junctions without putting mortar on outer faces or filling model holes.
    final maxBy = ((ny + 2) >> 1) + 1;
    final maxBz = ((nz + 2) >> 1) + 1;
    final byLimit = maxBy < b ? maxBy : b;
    final bzLimit = maxBz < b ? maxBz : b;
    final maxX = nx + 2;
    for (var y = 0; y < byLimit; y++) {
      final ySrc = y * b * b;
      final yDst = y * s * b;
      for (var z = 0; z < bzLimit; z++) {
        final srcRow = ySrc + z * b;
        final dstRow = yDst + z * s;
        final b0 = _blocks[srcRow];
        _x[dstRow] = b0 != 0 && _blocks[srcRow + 1] != 0 ? b0 : 0;
        var bx = 1;
        var dst = dstRow + 1;
        while (dst + 1 < dstRow + maxX) {
          final color = _blocks[srcRow + bx];
          _x[dst] = color;
          _x[dst + 1] = color != 0 && _blocks[srcRow + bx + 1] != 0 ? color : 0;
          bx++;
          dst += 2;
        }
        if (dst < dstRow + maxX) {
          _x[dst] = _blocks[srcRow + bx];
        }
      }
    }
    for (var sy = 0; sy < ny + 2; sy++) {
      final qy = sy - 1;
      final by = (qy + 2) >> 1;
      final dstSlice = sy * s * b;
      final srcSlice0 = by * s * b;
      if (qy.isEven) {
        for (var z = 0; z < bzLimit; z++) {
          final dst = dstSlice + z * s;
          final src = srcSlice0 + z * s;
          _xy.setRange(dst, dst + maxX, _x, src);
        }
      } else {
        final srcSlice1 = (by + 1) * s * b;
        for (var z = 0; z < bzLimit; z++) {
          final dst = dstSlice + z * s;
          final src0 = srcSlice0 + z * s;
          final src1 = srcSlice1 + z * s;
          for (var x = 0; x < maxX; x++) {
            final color = _x[src0 + x];
            _xy[dst + x] = color != 0 && _x[src1 + x] != 0 ? color : 0;
          }
        }
      }
    }
    if (buildOccupancy) {
      occupiedX.fillRange(0, occupiedX.length, 0);
      occupiedY.fillRange(0, occupiedY.length, 0);
      occupiedZ.fillRange(0, occupiedZ.length, 0);
      for (var y = 0; y < ny + 2; y++) {
        final iy = y - 1;
        final yWord = iy >> 5;
        final yBit = iy >= 0 && iy < 64 ? (1 << (iy & 31)).toUnsigned(32) : 0;
        final xySlice = y * s * b;
        final xyzSlice = y * s * s;
        for (var sz = 0; sz < nz + 2; sz++) {
          final iz = sz - 1;
          final zWord = iz >> 5;
          final zBit = iz >= 0 && iz < 64 ? (1 << (iz & 31)).toUnsigned(32) : 0;
          final src0 = xySlice + ((iz + 2) >> 1) * s;
          final dstRow = xyzSlice + sz * s;
          var ox0 = 0, ox1 = 0;
          if (iz.isEven) {
            for (var x = 0; x < maxX; x++) {
              final color = _xy[src0 + x];
              _xyz[dstRow + x] = color;
              if (color == 0) continue;
              final ix = x - 1;
              if (ix >= 0 && ix < 64) {
                if (ix < 32) {
                  ox0 |= 1 << ix;
                } else {
                  ox1 |= 1 << (ix - 32);
                }
              }
              if (yBit != 0) occupiedY[(sz * s + x) * 2 + yWord] |= yBit;
              if (zBit != 0) occupiedZ[(x * s + y) * 2 + zWord] |= zBit;
            }
          } else {
            final src1 = src0 + s;
            for (var x = 0; x < maxX; x++) {
              final color = _xy[src0 + x];
              final result = color != 0 && _xy[src1 + x] != 0 ? color : 0;
              _xyz[dstRow + x] = result;
              if (result == 0) continue;
              final ix = x - 1;
              if (ix >= 0 && ix < 64) {
                if (ix < 32) {
                  ox0 |= 1 << ix;
                } else {
                  ox1 |= 1 << (ix - 32);
                }
              }
              if (yBit != 0) occupiedY[(sz * s + x) * 2 + yWord] |= yBit;
              if (zBit != 0) occupiedZ[(x * s + y) * 2 + zWord] |= zBit;
            }
          }
          final oxSlot = (y * s + sz) * 2;
          occupiedX[oxSlot] = ox0;
          occupiedX[oxSlot + 1] = ox1;
        }
      }
    } else {
      for (var y = 0; y < ny + 2; y++) {
        final xySlice = y * s * b;
        final xyzSlice = y * s * s;
        for (var sz = 0; sz < nz + 2; sz++) {
          final iz = sz - 1;
          final src0 = xySlice + ((iz + 2) >> 1) * s;
          final dstRow = xyzSlice + sz * s;
          if (iz.isEven) {
            _xyz.setRange(dstRow, dstRow + maxX, _xy, src0);
          } else {
            final src1 = src0 + s;
            for (var x = 0; x < maxX; x++) {
              final color = _xy[src0 + x];
              _xyz[dstRow + x] = color != 0 && _xy[src1 + x] != 0 ? color : 0;
            }
          }
        }
      }
    }
    _expandedOwner = owner;
    return _xyz;
  }

  // Rounded facade samples include entire coarse cells in the halo. Match
  // those samples instead of retaining the sharp mesher's fine-cell halo,
  // otherwise the skin can acquire an unsupported region-edge fragment.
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
                  final chunk = job.chunks[(x: gx >> 4, y: cy, z: cz)];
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
    _blocks.fillRange(0, _blocks.length, 0);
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
                  final i = _ctz32(bits);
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
