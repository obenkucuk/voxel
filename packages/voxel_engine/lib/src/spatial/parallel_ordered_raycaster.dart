import '../core/voxel_chunk.dart';
import '../core/voxel_model.dart';

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int _stepsBefore(double deadline, double next, double delta) =>
    next < deadline ? ((deadline - next) / delta).ceil() : 0;

/// Zero-allocation batch raycaster for parallel orthographic visibility grids.
///
/// Precomputes direction reciprocals and step constants once for all rays while
/// preserving bit-for-bit `VoxelRayBoundaryPolicy.orderedTouches` semantics.
final class ParallelOrderedRaycaster {
  /// Creates a batch raycaster for parallel rays with direction `(dx, dy, dz)`
  /// through [model] and optional [overlay], optionally clamped to the given
  /// axis-aligned bounds.
  factory ParallelOrderedRaycaster({
    required VoxelGridReader model,
    VoxelGridReader? overlay,
    required double dx,
    required double dy,
    required double dz,
    int? minX,
    int? minY,
    int? minZ,
    int? maxX,
    int? maxY,
    int? maxZ,
  }) {
    assert(
      overlay == null ||
          (overlay.minX == model.minX &&
              overlay.minY == model.minY &&
              overlay.minZ == model.minZ &&
              overlay.maxX == model.maxX &&
              overlay.maxY == model.maxY &&
              overlay.maxZ == model.maxZ),
    );
    final stepX = dx.abs() >= 1e-12;
    final stepY = dy.abs() >= 1e-12;
    final stepZ = dz.abs() >= 1e-12;
    final invDx = stepX ? 1.0 / dx : 0.0;
    final invDy = stepY ? 1.0 / dy : 0.0;
    final invDz = stepZ ? 1.0 / dz : 0.0;
    return ParallelOrderedRaycaster._(
      model: model,
      overlay: overlay,
      dx: dx,
      dy: dy,
      dz: dz,
      width: model.width,
      height: model.height,
      depth: model.depth,
      originMinX: model.minX,
      originMinY: model.minY,
      originMinZ: model.minZ,
      boundMinX: minX ?? model.minX,
      boundMinY: minY ?? model.minY,
      boundMinZ: minZ ?? model.minZ,
      boundMaxX: maxX ?? model.maxX,
      boundMaxY: maxY ?? model.maxY,
      boundMaxZ: maxZ ?? model.maxZ,
      stepX: stepX,
      stepY: stepY,
      stepZ: stepZ,
      invDx: invDx,
      invDy: invDy,
      invDz: invDz,
      deltaX: invDx.abs(),
      deltaY: invDy.abs(),
      deltaZ: invDz.abs(),
      posX: dx > 0,
      posY: dy > 0,
      posZ: dz > 0,
    );
  }

  const ParallelOrderedRaycaster._({
    required this.model,
    required this.overlay,
    required this.dx,
    required this.dy,
    required this.dz,
    required this.width,
    required this.height,
    required this.depth,
    required this.originMinX,
    required this.originMinY,
    required this.originMinZ,
    required this.boundMinX,
    required this.boundMinY,
    required this.boundMinZ,
    required this.boundMaxX,
    required this.boundMaxY,
    required this.boundMaxZ,
    required this.stepX,
    required this.stepY,
    required this.stepZ,
    required this.invDx,
    required this.invDy,
    required this.invDz,
    required this.deltaX,
    required this.deltaY,
    required this.deltaZ,
    required this.posX,
    required this.posY,
    required this.posZ,
  });

  /// Primary voxel grid queried during ray traversal.
  final VoxelGridReader model;

  /// Optional secondary voxel grid unioned with [model] during occupancy tests.
  final VoxelGridReader? overlay;

  /// Ray direction X component.
  final double dx;

  /// Ray direction Y component.
  final double dy;

  /// Ray direction Z component.
  final double dz;

  /// Width of [model] along the X axis, used for flat hit index computation.
  final int width;

  /// Height of [model] along the Y axis, used for flat hit index computation.
  final int height;

  /// Depth of [model] along the Z axis, used for flat hit index computation.
  final int depth;

  /// Minimum X coordinate of [model] for local index translation.
  final int originMinX;

  /// Minimum Y coordinate of [model] for local index translation.
  final int originMinY;

  /// Minimum Z coordinate of [model] for local index translation.
  final int originMinZ;

  /// Inclusive lower X bound of the active traversal volume.
  final int boundMinX;

  /// Inclusive lower Y bound of the active traversal volume.
  final int boundMinY;

  /// Inclusive lower Z bound of the active traversal volume.
  final int boundMinZ;

  /// Exclusive upper X bound of the active traversal volume.
  final int boundMaxX;

  /// Exclusive upper Y bound of the active traversal volume.
  final int boundMaxY;

  /// Exclusive upper Z bound of the active traversal volume.
  final int boundMaxZ;

  /// Whether rays advance along the X axis (`dx.abs() >= 1e-12`).
  final bool stepX;

  /// Whether rays advance along the Y axis (`dy.abs() >= 1e-12`).
  final bool stepY;

  /// Whether rays advance along the Z axis (`dz.abs() >= 1e-12`).
  final bool stepZ;

  /// Precomputed reciprocal `1 / dx` when [stepX] is `true`, otherwise `0.0`.
  final double invDx;

  /// Precomputed reciprocal `1 / dy` when [stepY] is `true`, otherwise `0.0`.
  final double invDy;

  /// Precomputed reciprocal `1 / dz` when [stepZ] is `true`, otherwise `0.0`.
  final double invDz;

  /// Ray parameter distance between consecutive X grid planes.
  final double deltaX;

  /// Ray parameter distance between consecutive Y grid planes.
  final double deltaY;

  /// Ray parameter distance between consecutive Z grid planes.
  final double deltaZ;

  /// Whether [dx] is strictly positive.
  final bool posX;

  /// Whether [dy] is strictly positive.
  final bool posY;

  /// Whether [dz] is strictly positive.
  final bool posZ;

  /// Returns flat `(y * depth + z) * width + x` of the first occupied cell hit,
  /// or `-1` on miss. Allocates zero objects.
  int traceIndex(double ox, double oy, double oz) {
    if (boundMinX >= boundMaxX || boundMinY >= boundMaxY || boundMinZ >= boundMaxZ) {
      return -1;
    }
    var enter = 0.0, exit = double.infinity;

    if (!stepX) {
      if (ox < boundMinX || ox >= boundMaxX) return -1;
    } else {
      final a = (boundMinX - ox) * invDx, b = (boundMaxX - ox) * invDx;
      final near = a < b ? a : b, far = a < b ? b : a;
      if (near > enter) enter = near;
      if (far < exit) exit = far;
      if (enter > exit) return -1;
    }

    if (!stepY) {
      if (oy < boundMinY || oy >= boundMaxY) return -1;
    } else {
      final a = (boundMinY - oy) * invDy, b = (boundMaxY - oy) * invDy;
      final near = a < b ? a : b, far = a < b ? b : a;
      if (near > enter) enter = near;
      if (far < exit) exit = far;
      if (enter > exit) return -1;
    }

    if (!stepZ) {
      if (oz < boundMinZ || oz >= boundMaxZ) return -1;
    } else {
      final a = (boundMinZ - oz) * invDz, b = (boundMaxZ - oz) * invDz;
      final near = a < b ? a : b, far = a < b ? b : a;
      if (near > enter) enter = near;
      if (far < exit) exit = far;
      if (enter > exit) return -1;
    }

    if (!exit.isFinite || exit < 0) return -1;

    final px = ox + dx * enter;
    final py = oy + dy * enter;
    final pz = oz + dz * enter;
    var t = 0.0;
    final traversalExit = exit - enter;
    var x = px.floor();
    var y = py.floor();
    var z = pz.floor();
    if (x < boundMinX) {
      x = boundMinX;
    } else if (x >= boundMaxX) {
      x = boundMaxX - 1;
    }
    if (y < boundMinY) {
      y = boundMinY;
    } else if (y >= boundMaxY) {
      y = boundMaxY - 1;
    }
    if (z < boundMinZ) {
      z = boundMinZ;
    } else if (z >= boundMaxZ) {
      z = boundMaxZ - 1;
    }

    var nextX = stepX ? ((posX ? x + 1 : x) - px) * invDx : double.infinity;
    var nextY = stepY ? ((posY ? y + 1 : y) - py) * invDy : double.infinity;
    var nextZ = stepZ ? ((posZ ? z + 1 : z) - pz) * invDz : double.infinity;
    var cachedCx = 0x7fffffff, cachedCy = 0x7fffffff, cachedCz = 0x7fffffff;
    VoxelChunkReader? cachedChunk, cachedOverlay;
    VoxelChunkOccupancy? cachedOcc, cachedOverlayOcc;
    var hasFastOcc = false;
    final ov = overlay;

    while (t <= traversalExit) {
      if (x < boundMinX || x >= boundMaxX || y < boundMinY || y >= boundMaxY || z < boundMinZ || z >= boundMaxZ) {
        return -1;
      }
      final cx = x >> 4, cy = y >> 4, cz = z >> 4;
      if (cx != cachedCx || cy != cachedCy || cz != cachedCz) {
        cachedCx = cx;
        cachedCy = cy;
        cachedCz = cz;
        cachedChunk = model.chunkAt(cx, cy, cz);
        cachedOverlay = ov?.chunkAt(cx, cy, cz);
        if ((cachedChunk != null && cachedChunk.isFullySolid) ||
            (cachedOverlay != null && cachedOverlay.isFullySolid)) {
          return ((y - originMinY) * depth + (z - originMinZ)) * width + (x - originMinX);
        }
        cachedOcc = cachedChunk?.occupancy;
        cachedOverlayOcc = cachedOverlay?.occupancy;
        hasFastOcc = (cachedChunk == null || cachedOcc != null) && (cachedOverlay == null || cachedOverlayOcc != null);
      }
      final chunk = cachedChunk;
      final overlayChunk = cachedOverlay;
      if (chunk != null || overlayChunk != null) {
        if (hasFastOcc) {
          final bx = (x & 15) >> 2;
          final by = (y & 15) >> 2;
          final bz = (z & 15) >> 2;
          final b = (by << 4) | (bz << 2) | bx;
          final bWord = b >> 5;
          final bMask = 1 << (b & 31);
          final subOccupied =
              (cachedOcc != null && (cachedOcc.coarse4[bWord] & bMask) != 0) ||
              (cachedOverlayOcc != null && (cachedOverlayOcc.coarse4[bWord] & bMask) != 0);
          if (!subOccupied) {
            // Skip entire empty 4×4×4 sub-block while preserving orderedTouches ties.
            final xMin = x & ~3, yMin = y & ~3, zMin = z & ~3;
            var next = double.infinity;
            var normalAxis = -1;
            if (stepX) {
              final boundary = posX ? xMin + 4 : xMin;
              final skipped = posX ? boundary - x - 1 : x - boundary;
              final crossing = nextX + skipped * deltaX;
              if (crossing < next) {
                next = crossing;
                normalAxis = 0;
              }
            }
            if (stepY) {
              final boundary = posY ? yMin + 4 : yMin;
              final skipped = posY ? boundary - y - 1 : y - boundary;
              final crossing = nextY + skipped * deltaY;
              if (crossing <= next) {
                next = crossing;
                normalAxis = 1;
              }
            }
            if (stepZ) {
              final boundary = posZ ? zMin + 4 : zMin;
              final skipped = posZ ? boundary - z - 1 : z - boundary;
              final crossing = nextZ + skipped * deltaZ;
              if (crossing <= next) {
                next = crossing;
                normalAxis = 2;
              }
            }
            if (!next.isFinite) return -1;
            final countX = normalAxis == 0 ? (posX ? xMin + 4 - x - 1 : x - xMin) : _stepsBefore(next, nextX, deltaX);
            final countY = normalAxis == 1 ? (posY ? yMin + 4 - y - 1 : y - yMin) : _stepsBefore(next, nextY, deltaY);
            final countZ = normalAxis == 2 ? (posZ ? zMin + 4 - z - 1 : z - zMin) : _stepsBefore(next, nextZ, deltaZ);
            x += posX ? countX : -countX;
            y += posY ? countY : -countY;
            z += posZ ? countZ : -countZ;
            nextX += countX * deltaX;
            nextY += countY * deltaY;
            nextZ += countZ * deltaZ;
            if (normalAxis < 2 && nextZ == next) {
              z += posZ ? 1 : -1;
              nextZ += deltaZ;
            }
            if (normalAxis == 0 && nextY == next) {
              y += posY ? 1 : -1;
              nextY += deltaY;
            }
            if (normalAxis == 0) {
              x += posX ? 1 : -1;
              nextX += deltaX;
            } else if (normalAxis == 1) {
              y += posY ? 1 : -1;
              nextY += deltaY;
            } else {
              z += posZ ? 1 : -1;
              nextZ += deltaZ;
            }
            if (next > t) t = next;
            continue;
          }
          final local = (x & 15) | ((z & 15) << 4) | ((y & 15) << 8);
          final w = local >> 5;
          final m = 1 << (local & 31);
          if ((cachedOcc != null && (cachedOcc.cells[w] & m) != 0) ||
              (cachedOverlayOcc != null && (cachedOverlayOcc.cells[w] & m) != 0)) {
            return ((y - originMinY) * depth + (z - originMinZ)) * width + (x - originMinX);
          }
        } else {
          final local = (x & 15) | ((z & 15) << 4) | ((y & 15) << 8);
          if ((chunk?.get(local) ?? 0) != 0 || (overlayChunk?.get(local) ?? 0) != 0) {
            return ((y - originMinY) * depth + (z - originMinZ)) * width + (x - originMinX);
          }
        }
        // Step one voxel.
        var next = double.infinity;
        var normalAxis = -1;
        if (stepX && nextX < next) {
          next = nextX;
          normalAxis = 0;
        }
        if (stepY && nextY <= next) {
          next = nextY;
          normalAxis = 1;
        }
        if (stepZ && nextZ <= next) {
          next = nextZ;
          normalAxis = 2;
        }
        if (!next.isFinite) return -1;
        if (normalAxis == 0) {
          x += posX ? 1 : -1;
          nextX += deltaX;
        } else if (normalAxis == 1) {
          y += posY ? 1 : -1;
          nextY += deltaY;
        } else {
          z += posZ ? 1 : -1;
          nextZ += deltaZ;
        }
        if (next > t) t = next;
        continue;
      }

      // Skip entire empty 16³ chunk while preserving orderedTouches ties.
      var next = double.infinity;
      var normalAxis = -1;
      if (stepX) {
        final boundary = posX ? (cx + 1) * 16 : cx * 16;
        final skipped = posX ? boundary - x - 1 : x - boundary;
        final crossing = nextX + skipped * deltaX;
        if (crossing < next) {
          next = crossing;
          normalAxis = 0;
        }
      }
      if (stepY) {
        final boundary = posY ? (cy + 1) * 16 : cy * 16;
        final skipped = posY ? boundary - y - 1 : y - boundary;
        final crossing = nextY + skipped * deltaY;
        if (crossing <= next) {
          next = crossing;
          normalAxis = 1;
        }
      }
      if (stepZ) {
        final boundary = posZ ? (cz + 1) * 16 : cz * 16;
        final skipped = posZ ? boundary - z - 1 : z - boundary;
        final crossing = nextZ + skipped * deltaZ;
        if (crossing <= next) {
          next = crossing;
          normalAxis = 2;
        }
      }
      if (!next.isFinite) return -1;
      final countX = normalAxis == 0 ? (posX ? (cx + 1) * 16 - x - 1 : x - cx * 16) : _stepsBefore(next, nextX, deltaX);
      final countY = normalAxis == 1 ? (posY ? (cy + 1) * 16 - y - 1 : y - cy * 16) : _stepsBefore(next, nextY, deltaY);
      final countZ = normalAxis == 2 ? (posZ ? (cz + 1) * 16 - z - 1 : z - cz * 16) : _stepsBefore(next, nextZ, deltaZ);
      x += posX ? countX : -countX;
      y += posY ? countY : -countY;
      z += posZ ? countZ : -countZ;
      nextX += countX * deltaX;
      nextY += countY * deltaY;
      nextZ += countZ * deltaZ;
      if (normalAxis < 2 && nextZ == next) {
        z += posZ ? 1 : -1;
        nextZ += deltaZ;
      }
      if (normalAxis == 0 && nextY == next) {
        y += posY ? 1 : -1;
        nextY += deltaY;
      }
      if (normalAxis == 0) {
        x += posX ? 1 : -1;
        nextX += deltaX;
      } else if (normalAxis == 1) {
        y += posY ? 1 : -1;
        nextY += deltaY;
      } else {
        z += posZ ? 1 : -1;
        nextZ += deltaZ;
      }
      if (next > t) t = next;
    }
    return -1;
  }
}
