import 'dart:math' as math;
import 'dart:typed_data';

import 'voxel_model.dart';

/// A merged exterior rectangle in integer grid boundary coordinates.
typedef VoxelMaskFace = ({int axis, int sign, int plane, int u, int v, int width, int height});

int _ctz32(int bits) => (bits & -bits).toUnsigned(32).bitLength - 1;

/// Sparse `16³` binary occupancy grid with `4×4×4` subchunk occupancy masks.
///
/// Serves as the shared bitmask substrate for permanent obstacle layers (walls,
/// layer masks), fast 32-bit binary greedy meshing, and hierarchical zero-alloc
/// boundary-closed DDA ray traversal.
final class VoxelMaskGrid {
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
    return VoxelMaskGrid._(width, height, depth, count, Map.unmodifiable(chunks));
  }

  VoxelMaskGrid._(this.width, this.height, this.depth, this.length, this._chunks);

  /// Board dimensions in integer grid cells.
  final int width, height, depth;

  /// Total occupied cell count.
  final int length;
  final Map<int, VoxelMaskChunk> _chunks;
  List<VoxelCell>? _cellsCache;

  /// Whether the grid contains zero occupied cells.
  bool get isEmpty => length == 0;

  /// Whether the grid contains at least one occupied cell.
  bool get isNotEmpty => length != 0;

  /// All occupied `16³` chunks keyed by [packChunkKey].
  Iterable<VoxelMaskChunk> get chunks => _chunks.values;

  /// Looks up an occupied `16³` chunk by chunk coordinates, or `null` if air.
  VoxelMaskChunk? chunkAt(int cx, int cy, int cz) {
    if (cx < 0 || cy < 0 || cz < 0) return null;
    return _chunks[packChunkKey(cx, cy, cz)];
  }

  /// Packs non-negative chunk coordinates (`0..65535`) into a Web-safe 51-bit key.
  static int packChunkKey(int cx, int cy, int cz) {
    assert(cx >= 0 && cy >= 0 && cz >= 0 && cx < 65536 && cy < 65536 && cz < 65536);
    return (cx * 0x100000000) + (cy << 16) + cz;
  }

  /// Whether the given `16³` chunk contains at least one occupied cell.
  bool hasChunk(ChunkKey chunk) => chunkAt(chunk.x, chunk.y, chunk.z) != null;

  /// Zero-allocation occupancy lookup at `(x, y, z)`.
  bool containsXYZ(int x, int y, int z) {
    if (x < 0 || y < 0 || z < 0 || x >= width || y >= height || z >= depth) {
      return false;
    }
    final chunk = _chunks[packChunkKey(x >> 4, y >> 4, z >> 4)];
    if (chunk == null) return false;
    return chunk.containsLocal(x & 15, y & 15, z & 15);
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

    // Clip against grid bounds [0..width] x [0..height] x [0..depth].
    if (dx.abs() < 1e-12) {
      if (ox < 0 || ox > width) return null;
    } else {
      final a = -ox / dx, b = (width - ox) / dx;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
    }
    if (dy.abs() < 1e-12) {
      if (oy < 0 || oy > height) return null;
    } else {
      final a = -oy / dy, b = (height - oy) / dy;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
    }
    if (dz.abs() < 1e-12) {
      if (oz < 0 || oz > depth) return null;
    } else {
      final a = -oz / dz, b = (depth - oz) / dz;
      near = math.max(near, math.min(a, b));
      far = math.min(far, math.max(a, b));
    }
    if (near > far) return null;

    final maxX = width - 1, maxY = height - 1, maxZ = depth - 1;
    var t = near;
    while (t <= far) {
      final gx = ox + dx * t;
      final rx = gx.round();
      final onX = (gx - rx).abs() < 1e-9;
      final lowX = (onX ? rx - 1 : gx.floor()).clamp(0, maxX);
      final highX = (onX ? rx : lowX).clamp(0, maxX);
      final cellX = dx < 0 ? lowX : highX;

      final gy = oy + dy * t;
      final ry = gy.round();
      final onY = (gy - ry).abs() < 1e-9;
      final lowY = (onY ? ry - 1 : gy.floor()).clamp(0, maxY);
      final highY = (onY ? ry : lowY).clamp(0, maxY);
      final cellY = dy < 0 ? lowY : highY;

      final gz = oz + dz * t;
      final rz = gz.round();
      final onZ = (gz - rz).abs() < 1e-9;
      final lowZ = (onZ ? rz - 1 : gz.floor()).clamp(0, maxZ);
      final highZ = (onZ ? rz : lowZ).clamp(0, maxZ);
      final cellZ = dz < 0 ? lowZ : highZ;

      for (var x = lowX; x <= highX; x++) {
        for (var y = lowY; y <= highY; y++) {
          for (var z = lowZ; z <= highZ; z++) {
            if (containsXYZ(x, y, z)) return t;
          }
        }
      }
      if (t >= far) return null;

      final parallelBoundary =
          (dx.abs() < 1e-12 && lowX != highX) ||
          (dy.abs() < 1e-12 && lowY != highY) ||
          (dz.abs() < 1e-12 && lowZ != highZ);

      var stepShift = 0; // 0 => 1-cell step, 2 => 4x4x4 brick skip, 4 => 16^3 chunk skip
      if (!parallelBoundary) {
        final chunk = chunkAt(cellX >> 4, cellY >> 4, cellZ >> 4);
        if (chunk == null) {
          stepShift = 4;
        } else if ((lowX >> 2) == (highX >> 2) &&
            (lowY >> 2) == (highY >> 2) &&
            (lowZ >> 2) == (highZ >> 2) &&
            !chunk.hasSubchunk((cellX & 15) >> 2, (cellY & 15) >> 2, (cellZ & 15) >> 2)) {
          stepShift = 2;
        }
      }

      var next = double.infinity;
      if (dx.abs() >= 1e-12) {
        final boundary = stepShift == 0
            ? cellX + (dx > 0 ? 1 : 0)
            : (((cellX >> stepShift) << stepShift) + (dx > 0 ? (1 << stepShift) : 0)).clamp(0, width);
        next = math.min(next, (boundary - ox) / dx);
      }
      if (dy.abs() >= 1e-12) {
        final boundary = stepShift == 0
            ? cellY + (dy > 0 ? 1 : 0)
            : (((cellY >> stepShift) << stepShift) + (dy > 0 ? (1 << stepShift) : 0)).clamp(0, height);
        next = math.min(next, (boundary - oy) / dy);
      }
      if (dz.abs() >= 1e-12) {
        final boundary = stepShift == 0
            ? cellZ + (dz > 0 ? 1 : 0)
            : (((cellZ >> stepShift) << stepShift) + (dz > 0 ? (1 << stepShift) : 0)).clamp(0, depth);
        next = math.min(next, (boundary - oz) / dz);
      }
      if (!next.isFinite || next <= t) return null;
      t = math.min(next, far);
    }
    return null;
  }
}

/// One occupied `16³` bitmask chunk with a `4×4×4` subchunk summary mask.
final class VoxelMaskChunk {
  VoxelMaskChunk._(this.cx, this.cy, this.cz);

  /// Chunk coordinates in `16`-cell steps.
  final int cx, cy, cz;

  /// `128 × uint32 = 4096` bits indexed by `(ly << 8) | (lz << 4) | lx`.
  final Uint32List bits = Uint32List(128);

  /// `64`-bit (`2 × uint32`) summary mask for `4×4×4` bricks inside this chunk.
  final Uint32List subMask = Uint32List(2);

  /// Whether local coordinate `(lx, ly, lz)` (`0..15`) is occupied.
  bool containsLocal(int lx, int ly, int lz) {
    final index = (ly << 8) | (lz << 4) | lx;
    return (bits[index >> 5] & (1 << (index & 31))) != 0;
  }

  /// Whether the `4×4×4` subchunk `(sx, sy, sz)` (`0..3`) has any occupied bit.
  bool hasSubchunk(int sx, int sy, int sz) =>
      (subMask[sy >> 1] & (1 << (((sy & 1) << 4) | (sz << 2) | sx))) != 0;

  /// Invokes [action] with global `(x, y, z)` for every set bit in this chunk.
  void forEachGlobalCell(void Function(int x, int y, int z) action) {
    final bx = cx << 4, by = cy << 4, bz = cz << 4;
    for (var w = 0; w < bits.length; w++) {
      var word = bits[w];
      if (word == 0) continue;
      final base = w << 5;
      while (word != 0) {
        final bit = _ctz32(word);
        final idx = base | bit;
        action(bx + (idx & 15), by + (idx >> 8), bz + ((idx >> 4) & 15));
        word &= word - 1;
      }
    }
  }
}
