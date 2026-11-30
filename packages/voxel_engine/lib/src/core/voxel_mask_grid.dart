import 'dart:math' as math;
import 'dart:typed_data';

import 'voxel_bit_ops.dart';
import 'voxel_chunk.dart';
import 'voxel_model.dart';

/// A merged exterior rectangle in integer grid boundary coordinates.
typedef VoxelMaskFace = ({int axis, int sign, int plane, int u, int v, int width, int height});

/// Sparse `16³` binary occupancy grid with `4×4×4` subchunk occupancy masks.
///
/// Serves as the shared bitmask substrate for permanent obstacle layers (walls,
/// layer masks), fast 32-bit binary greedy meshing, and hierarchical zero-alloc
/// boundary-closed DDA ray traversal.
final class VoxelMaskGrid implements VoxelGridReader {
  /// Builds an immutable bitmask grid validated within `0..width/height/depth`.
  factory VoxelMaskGrid({
    required int width,
    required int height,
    required int depth,
    required Iterable<VoxelCell> cells,
  }) {
    if (width <= 0 || height <= 0 || depth <= 0) {
      throw ArgumentError('Grid dimensions must be positive.');
    }
    final chunks = <int, VoxelMaskChunk>{};
    var count = 0;
    for (final cell in cells) {
      final x = cell.x, y = cell.y, z = cell.z;
      if (x < 0 || x >= width || y < 0 || y >= height || z < 0 || z >= depth) {
        throw ArgumentError.value(cell, 'cells', 'Cell outside grid.');
      }
      final cx = x >> 4, cy = y >> 4, cz = z >> 4;
      final key = packChunkKey(cx, cy, cz);
      final chunk = chunks.putIfAbsent(key, () => VoxelMaskChunk._(cx, cy, cz));
      final lx = x & 15, ly = y & 15, lz = z & 15;
      final index = (ly << 8) | (lz << 4) | lx;
      final word = index >> 5;
      final bit = 1 << (index & 31);
      if ((chunk.bits[word] & bit) != 0) {
        throw ArgumentError.value(cell, 'cells', 'Duplicate cell.');
      }
      chunk.bits[word] |= bit;
      chunk.subMask[ly >> 3] |= 1 << (((ly & 4) << 2) | ((lz >> 2) << 2) | (lx >> 2));
      count++;
    }
    final chunksX = (width + 15) >> 4;
    final chunksY = (height + 15) >> 4;
    final chunksZ = (depth + 15) >> 4;
    final totalChunks = chunksX * chunksY * chunksZ;
    List<VoxelMaskChunk?>? flatChunks;
    if (totalChunks <= _maxFlatChunks) {
      flatChunks = List<VoxelMaskChunk?>.filled(totalChunks, null);
      for (final c in chunks.values) {
        flatChunks[(c.cy * chunksZ + c.cz) * chunksX + c.cx] = c;
      }
    }
    return VoxelMaskGrid._(width, height, depth, count, chunksX, chunksY, chunksZ, chunks, flatChunks);
  }

  VoxelMaskGrid._(
    this.width,
    this.height,
    this.depth,
    this.length,
    this._chunksX,
    this._chunksY,
    this._chunksZ,
    this._chunks,
    this._flatChunks,
  );

  static const int _maxFlatChunks = 4096;

  /// Board dimensions in integer grid cells.
  @override
  final int width, height, depth;

  @override
  int get minX => 0;
  @override
  int get minY => 0;
  @override
  int get minZ => 0;
  @override
  int get maxX => width;
  @override
  int get maxY => height;
  @override
  int get maxZ => depth;

  /// Total occupied cell count.
  final int length;
  final int _chunksX, _chunksY, _chunksZ;
  final Map<int, VoxelMaskChunk> _chunks;
  final List<VoxelMaskChunk?>? _flatChunks;
  List<VoxelCell>? _cellsCache;

  /// Whether the grid contains zero occupied cells.
  bool get isEmpty => length == 0;

  /// Whether the grid contains at least one occupied cell.
  bool get isNotEmpty => length != 0;

  /// All occupied `16³` chunks keyed by [packChunkKey].
  Iterable<VoxelMaskChunk> get chunks => _chunks.values;

  /// Looks up an occupied `16³` chunk by chunk coordinates, or `null` if air.
  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelMaskChunk? chunkAt(int cx, int cy, int cz) {
    if (cx < 0 || cy < 0 || cz < 0 || cx >= _chunksX || cy >= _chunksY || cz >= _chunksZ) {
      return null;
    }
    final flat = _flatChunks;
    if (flat != null) {
      return flat[(cy * _chunksZ + cz) * _chunksX + cx];
    }
    return _chunks[packChunkKey(cx, cy, cz)];
  }

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  VoxelMaskChunk? chunkReader(ChunkKey key) => chunkAt(key.x, key.y, key.z);

  /// Packs non-negative chunk coordinates (`0..131071`) into the canonical
  /// Web-safe 51-bit [PackedChunkKey] layout.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int packChunkKey(int cx, int cy, int cz) => PackedChunkKey.fromCoords(cx, cy, cz).raw;

  /// Whether the given `16³` chunk contains at least one occupied cell.
  bool hasChunk(ChunkKey chunk) => chunkAt(chunk.x, chunk.y, chunk.z) != null;

  /// Zero-allocation occupancy lookup at `(x, y, z)`.
  bool containsXYZ(int x, int y, int z) {
    if (x < 0 || y < 0 || z < 0 || x >= width || y >= height || z >= depth) {
      return false;
    }
    final cx = x >> 4, cy = y >> 4, cz = z >> 4;
    final flat = _flatChunks;
    final chunk = flat != null ? flat[(cy * _chunksZ + cz) * _chunksX + cx] : _chunks[packChunkKey(cx, cy, cz)];
    return chunk != null && chunk.containsLocal(x & 15, y & 15, z & 15);
  }

  /// Occupancy lookup for a [VoxelCell].
  bool contains(VoxelCell cell) => containsXYZ(cell.x, cell.y, cell.z);

  /// Invokes [action] for every occupied `(x, y, z)` cell without building lists.
  void forEachCell(void Function(int x, int y, int z) action) {
    for (final chunk in _chunks.values) {
      chunk.forEachGlobalCell(action);
    }
  }

  /// Unmodifiable list of occupied cells, built lazily on first access.
  List<VoxelCell> get cells => _cellsCache ??= _collectCells();

  List<VoxelCell> _collectCells() {
    if (length == 0) return const [];
    final out = <VoxelCell>[];
    forEachCell((x, y, z) => out.add((x: x, y: y, z: z)));
    return List.unmodifiable(out);
  }

  /// First occupied interval along an unnormalized ray in unit-cell coordinates.
  ///
  /// Uses a closed-boundary predicate (`1e-9` slab snap) plus hierarchical
  /// `16³` chunk and `4×4×4` brick skipping with zero heap allocations.
  double? raycast(
    double ox,
    double oy,
    double oz,
    double dx,
    double dy,
    double dz, {
    double maxDistance = double.infinity,
  }) {
    if (isEmpty || maxDistance.isNaN || maxDistance < 0) return null;
    if (!ox.isFinite || !oy.isFinite || !oz.isFinite || !dx.isFinite || !dy.isFinite || !dz.isFinite) {
      return null;
    }
    var near = 0.0, far = maxDistance;
    final activeX = dx.abs() >= 1e-12;
    final activeY = dy.abs() >= 1e-12;
    final activeZ = dz.abs() >= 1e-12;
    final invDx = activeX ? 1.0 / dx : 0.0;
    final invDy = activeY ? 1.0 / dy : 0.0;
    final invDz = activeZ ? 1.0 / dz : 0.0;

    // Clip against grid bounds [0..width] x [0..height] x [0..depth].
    if (!activeX) {
      if (ox < 0 || ox > width) return null;
    } else {
      final a = -ox * invDx, b = (width - ox) * invDx;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
    }
    if (!activeY) {
      if (oy < 0 || oy > height) return null;
    } else {
      final a = -oy * invDy, b = (height - oy) * invDy;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
    }
    if (!activeZ) {
      if (oz < 0 || oz > depth) return null;
    } else {
      final a = -oz * invDz, b = (depth - oz) * invDz;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
    }
    if (near > far) return null;

    final maxX = width - 1, maxY = height - 1, maxZ = depth - 1;
    final posX = dx > 0 ? 1 : 0, posY = dy > 0 ? 1 : 0, posZ = dz > 0 ? 1 : 0;
    final flat = _flatChunks;
    final chunksX = _chunksX, chunksZ = _chunksZ;
    final chunks = _chunks;
    var t = near;
    while (t <= far) {
      final gx = ox + dx * t;
      final rx = gx.round();
      final int lowX, highX;
      if ((gx - rx).abs() < 1e-9) {
        lowX = (rx - 1).clamp(0, maxX);
        highX = rx.clamp(0, maxX);
      } else {
        lowX = highX = gx.floor().clamp(0, maxX);
      }
      final cellX = dx < 0 ? lowX : highX;

      final gy = oy + dy * t;
      final ry = gy.round();
      final int lowY, highY;
      if ((gy - ry).abs() < 1e-9) {
        lowY = (ry - 1).clamp(0, maxY);
        highY = ry.clamp(0, maxY);
      } else {
        lowY = highY = gy.floor().clamp(0, maxY);
      }
      final cellY = dy < 0 ? lowY : highY;

      final gz = oz + dz * t;
      final rz = gz.round();
      final int lowZ, highZ;
      if ((gz - rz).abs() < 1e-9) {
        lowZ = (rz - 1).clamp(0, maxZ);
        highZ = rz.clamp(0, maxZ);
      } else {
        lowZ = highZ = gz.floor().clamp(0, maxZ);
      }
      final cellZ = dz < 0 ? lowZ : highZ;

      var stepShift = 0; // 0 => 1-cell step, 2 => 4x4x4 brick skip, 4 => 16^3 chunk skip
      final sameChunk = (lowX >> 4) == (highX >> 4) && (lowY >> 4) == (highY >> 4) && (lowZ >> 4) == (highZ >> 4);
      if (sameChunk) {
        final cx = lowX >> 4, cy = lowY >> 4, cz = lowZ >> 4;
        final chunk = flat != null ? flat[(cy * chunksZ + cz) * chunksX + cx] : chunks[packChunkKey(cx, cy, cz)];
        if (chunk == null) {
          if (t >= far) return null;
          final parallelBoundary =
              (!activeX && lowX != highX) || (!activeY && lowY != highY) || (!activeZ && lowZ != highZ);
          if (!parallelBoundary) stepShift = 4;
        } else {
          final sameBrick = (lowX >> 2) == (highX >> 2) && (lowY >> 2) == (highY >> 2) && (lowZ >> 2) == (highZ >> 2);
          if (sameBrick && !chunk.hasSubchunk((lowX & 15) >> 2, (lowY & 15) >> 2, (lowZ & 15) >> 2)) {
            if (t >= far) return null;
            final parallelBoundary =
                (!activeX && lowX != highX) || (!activeY && lowY != highY) || (!activeZ && lowZ != highZ);
            if (!parallelBoundary) stepShift = 2;
          } else {
            for (var x = lowX; x <= highX; x++) {
              for (var y = lowY; y <= highY; y++) {
                for (var z = lowZ; z <= highZ; z++) {
                  if (chunk.containsLocal(x & 15, y & 15, z & 15)) return t;
                }
              }
            }
            if (t >= far) return null;
          }
        }
      } else {
        for (var x = lowX; x <= highX; x++) {
          for (var y = lowY; y <= highY; y++) {
            for (var z = lowZ; z <= highZ; z++) {
              if (containsXYZ(x, y, z)) return t;
            }
          }
        }
        if (t >= far) return null;
      }

      var next = double.infinity;
      if (stepShift == 0) {
        if (activeX) next = math.min(next, (cellX + posX - ox) * invDx);
        if (activeY) next = math.min(next, (cellY + posY - oy) * invDy);
        if (activeZ) next = math.min(next, (cellZ + posZ - oz) * invDz);
      } else {
        final step = 1 << stepShift;
        if (activeX) {
          final boundary = (((cellX >> stepShift) << stepShift) + (posX != 0 ? step : 0)).clamp(0, width);
          next = math.min(next, (boundary - ox) * invDx);
        }
        if (activeY) {
          final boundary = (((cellY >> stepShift) << stepShift) + (posY != 0 ? step : 0)).clamp(0, height);
          next = math.min(next, (boundary - oy) * invDy);
        }
        if (activeZ) {
          final boundary = (((cellZ >> stepShift) << stepShift) + (posZ != 0 ? step : 0)).clamp(0, depth);
          next = math.min(next, (boundary - oz) * invDz);
        }
      }
      if (!next.isFinite || next <= t) return null;
      t = math.min(next, far);
    }
    return null;
  }
}

/// One occupied `16³` bitmask chunk with a `4×4×4` subchunk summary mask.
/// Implements [VoxelChunkReader] so [VoxelMaskGrid] plugs directly into
/// [raycastVoxels] and [ParallelOrderedRaycaster] without copying into a
/// 32-bit [VoxelModel].
final class VoxelMaskChunk implements VoxelChunkReader {
  VoxelMaskChunk._(this.cx, this.cy, this.cz);

  /// Chunk coordinates in `16`-cell steps.
  final int cx, cy, cz;

  /// `128 × uint32 = 4096` bits indexed by `(ly << 8) | (lz << 4) | lx`.
  final Uint32List bits = Uint32List(128);

  /// `64`-bit (`2 × uint32`) summary mask for `4×4×4` bricks inside this chunk.
  final Uint32List subMask = Uint32List(2);

  late final VoxelChunkOccupancy _occupancy = VoxelChunkOccupancy(bits, subMask);

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get(int index) => (bits[index >> 5] & (1 << (index & 31))) != 0 ? 0xFFFFFFFF : 0;

  @override
  bool get isFullySolid {
    for (var i = 0; i < 128; i++) {
      if (bits[i] != 0xFFFFFFFF) return false;
    }
    return true;
  }

  @override
  VoxelChunkOccupancy get occupancy => _occupancy;

  @override
  void forEachOccupied(void Function(int index, int color) visit) {
    for (var w = 0; w < bits.length; w++) {
      var word = bits[w];
      if (word == 0) continue;
      final base = w << 5;
      while (word != 0) {
        final bit = ctz32(word);
        visit(base | bit, 0xFFFFFFFF);
        word &= word - 1;
      }
    }
  }

  /// Whether local coordinate `(lx, ly, lz)` (`0..15`) is occupied.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool containsLocal(int lx, int ly, int lz) {
    final index = (ly << 8) | (lz << 4) | lx;
    return (bits[index >> 5] & (1 << (index & 31))) != 0;
  }

  /// Whether the `4×4×4` subchunk `(sx, sy, sz)` (`0..3`) has any occupied bit.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool hasSubchunk(int sx, int sy, int sz) => (subMask[sy >> 1] & (1 << (((sy & 1) << 4) | (sz << 2) | sx))) != 0;

  /// Invokes [action] with global `(x, y, z)` for every set bit in this chunk.
  void forEachGlobalCell(void Function(int x, int y, int z) action) {
    final bx = cx << 4, by = cy << 4, bz = cz << 4;
    for (var w = 0; w < bits.length; w++) {
      var word = bits[w];
      if (word == 0) continue;
      final base = w << 5;
      while (word != 0) {
        final bit = ctz32(word);
        final idx = base | bit;
        action(bx + (idx & 15), by + (idx >> 8), bz + ((idx >> 4) & 15));
        word &= word - 1;
      }
    }
  }
}
