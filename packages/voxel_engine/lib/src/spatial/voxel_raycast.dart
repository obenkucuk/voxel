import 'dart:math' as math;

import '../core/voxel_model.dart';

typedef VoxelHit = ({VoxelCell cell, VoxelCell normal});

/// Whether a ray visits cells touched only at an edge or corner.
enum VoxelRayBoundaryPolicy {
  interiorOnly,

  /// On simultaneous crossings, visit Z, then Y, then X before the diagonal.
  orderedTouches,
}

/// Amanatides–Woo grid traversal, skipping complete absent chunks.
/// O(crossed occupied cells + crossed empty chunks), zero per-step allocations.
VoxelHit? raycastVoxels(
  VoxelGridReader model,
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz, {
  double maxDistance = double.infinity,
  VoxelRayBoundaryPolicy boundaryPolicy = VoxelRayBoundaryPolicy.interiorOnly,
  VoxelGridReader? overlay,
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
  final ordered = boundaryPolicy == VoxelRayBoundaryPolicy.orderedTouches;
  final minX = model.minX, minY = model.minY, minZ = model.minZ;
  final maxX = model.maxX, maxY = model.maxY, maxZ = model.maxZ;
  if (minX >= maxX || minY >= maxY || minZ >= maxZ) return null;
  var enter = 0.0, exit = maxDistance, enterAxis = -1;

  // X slab
  if (dx.abs() < 1e-12) {
    if (ox < minX || ox >= maxX) return null;
  } else {
    final a = (minX - ox) / dx, b = (maxX - ox) / dx;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (near > enter) {
      enter = near;
      enterAxis = 0;
    }
    if (far < exit) exit = far;
    if (enter > exit) return null;
  }

  // Y slab
  if (dy.abs() < 1e-12) {
    if (oy < minY || oy >= maxY) return null;
  } else {
    final a = (minY - oy) / dy, b = (maxY - oy) / dy;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (near > enter) {
      enter = near;
      enterAxis = 1;
    }
    if (far < exit) exit = far;
    if (enter > exit) return null;
  }

  // Z slab
  if (dz.abs() < 1e-12) {
    if (oz < minZ || oz >= maxZ) return null;
  } else {
    final a = (minZ - oz) / dz, b = (maxZ - oz) / dz;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (near > enter) {
      enter = near;
      enterAxis = 2;
    }
    if (far < exit) exit = far;
    if (enter > exit) return null;
  }

  if (!exit.isFinite || exit < 0) return null;

  final stepX = dx.abs() >= 1e-12;
  final stepY = dy.abs() >= 1e-12;
  final stepZ = dz.abs() >= 1e-12;
  final invDx = stepX ? 1.0 / dx : 0.0;
  final invDy = stepY ? 1.0 / dy : 0.0;
  final invDz = stepZ ? 1.0 / dz : 0.0;

  final px = ordered ? ox + dx * enter : 0.0;
  final py = ordered ? oy + dy * enter : 0.0;
  final pz = ordered ? oz + dz * enter : 0.0;
  var t = ordered ? 0.0 : enter + 1e-7;
  final traversalExit = ordered ? exit - enter : exit;
  var x = (ordered ? px : ox + dx * t).floor();
  var y = (ordered ? py : oy + dy * t).floor();
  var z = (ordered ? pz : oz + dz * t).floor();
  if (ordered) {
    x = x.clamp(minX, maxX - 1);
    y = y.clamp(minY, maxY - 1);
    z = z.clamp(minZ, maxZ - 1);
  }
  final deltaX = invDx.abs(), deltaY = invDy.abs(), deltaZ = invDz.abs();
  var nextX = ordered && stepX ? ((dx > 0 ? x + 1 : x) - px) * invDx : double.infinity;
  var nextY = ordered && stepY ? ((dy > 0 ? y + 1 : y) - py) * invDy : double.infinity;
  var nextZ = ordered && stepZ ? ((dz > 0 ? z + 1 : z) - pz) * invDz : double.infinity;
  var normalAxis = enterAxis;
  var cachedCx = 0x7fffffff, cachedCy = 0x7fffffff, cachedCz = 0x7fffffff;
  VoxelChunkReader? cachedChunk, cachedOverlay;

  while (t <= traversalExit) {
    if (x < minX || x >= maxX || y < minY || y >= maxY || z < minZ || z >= maxZ) {
      return null;
    }
    final cx = x >> 4, cy = y >> 4, cz = z >> 4;
    if (cx != cachedCx || cy != cachedCy || cz != cachedCz) {
      cachedCx = cx;
      cachedCy = cy;
      cachedCz = cz;
      cachedChunk = model.chunkAt(cx, cy, cz);
      cachedOverlay = overlay?.chunkAt(cx, cy, cz);
    }
    final chunk = cachedChunk;
    final overlayChunk = cachedOverlay;
    final local = chunk != null || overlayChunk != null ? VoxelModel.localIndex(x, y, z) : 0;
    if ((chunk?.get(local) ?? 0) != 0 || (overlayChunk?.get(local) ?? 0) != 0) {
      final nx = normalAxis == 0 ? (dx > 0 ? -1 : 1) : 0;
      final ny = normalAxis == 1 ? (dy > 0 ? -1 : 1) : (normalAxis < 0 ? 1 : 0);
      final nz = normalAxis == 2 ? (dz > 0 ? -1 : 1) : 0;
      return (cell: (x: x, y: y, z: z), normal: (x: nx, y: ny, z: nz));
    }
    final skipChunk = chunk == null && overlayChunk == null;
    var next = double.infinity;
    if (stepX) {
      final boundary = skipChunk ? (dx > 0 ? (cx + 1) * 16 : cx * 16) : (dx > 0 ? x + 1 : x);
      final skipped = ordered && skipChunk ? (dx > 0 ? boundary - x - 1 : x - boundary) : 0;
      final crossing = ordered ? nextX + skipped * deltaX : (boundary - ox) * invDx;
      if (crossing < next) {
        next = crossing;
        normalAxis = 0;
      }
    }
    if (stepY) {
      final boundary = skipChunk ? (dy > 0 ? (cy + 1) * 16 : cy * 16) : (dy > 0 ? y + 1 : y);
      final skipped = ordered && skipChunk ? (dy > 0 ? boundary - y - 1 : y - boundary) : 0;
      final crossing = ordered ? nextY + skipped * deltaY : (boundary - oy) * invDy;
      if (crossing < next || (ordered && crossing == next)) {
        next = crossing;
        normalAxis = 1;
      }
    }
    if (stepZ) {
      final boundary = skipChunk ? (dz > 0 ? (cz + 1) * 16 : cz * 16) : (dz > 0 ? z + 1 : z);
      final skipped = ordered && skipChunk ? (dz > 0 ? boundary - z - 1 : z - boundary) : 0;
      final crossing = ordered ? nextZ + skipped * deltaZ : (boundary - oz) * invDz;
      if (crossing < next || (ordered && crossing == next)) {
        next = crossing;
        normalAxis = 2;
      }
    }
    if (!next.isFinite) return null;
    if (!ordered) {
      t = math.max(t + 1e-7, next + 1e-7);
      x = (ox + dx * t).floor();
      y = (oy + dy * t).floor();
      z = (oz + dz * t).floor();
      continue;
    }
    if (skipChunk) {
      // Only crossings strictly before this chunk edge can be skipped. Equal
      // crossings remain pending and are visited one axis at a time.
      final countX = normalAxis == 0
          ? (dx > 0 ? (cx + 1) * 16 - x - 1 : x - cx * 16)
          : _stepsBefore(next, nextX, deltaX);
      final countY = normalAxis == 1
          ? (dy > 0 ? (cy + 1) * 16 - y - 1 : y - cy * 16)
          : _stepsBefore(next, nextY, deltaY);
      final countZ = normalAxis == 2
          ? (dz > 0 ? (cz + 1) * 16 - z - 1 : z - cz * 16)
          : _stepsBefore(next, nextZ, deltaZ);
      x += dx > 0 ? countX : -countX;
      y += dy > 0 ? countY : -countY;
      z += dz > 0 ? countZ : -countZ;
      nextX += countX * deltaX;
      nextY += countY * deltaY;
      nextZ += countZ * deltaZ;
      // A higher-priority interior plane at the same instant is crossed
      // before leaving this empty chunk through the selected boundary.
      if (normalAxis < 2 && nextZ == next) {
        z += dz > 0 ? 1 : -1;
        nextZ += deltaZ;
      }
      if (normalAxis == 0 && nextY == next) {
        y += dy > 0 ? 1 : -1;
        nextY += deltaY;
      }
    }
    switch (normalAxis) {
      case 0:
        x += dx > 0 ? 1 : -1;
        nextX += deltaX;
      case 1:
        y += dy > 0 ? 1 : -1;
        nextY += deltaY;
      case 2:
        z += dz > 0 ? 1 : -1;
        nextZ += deltaZ;
    }
    t = math.max(t, next);
  }
  return null;
}

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int _stepsBefore(double deadline, double next, double delta) =>
    next < deadline ? ((deadline - next) / delta).ceil() : 0;

/// Zero-allocation batch raycaster for parallel orthographic visibility grids.
/// Precomputes direction reciprocals and step constants once for all rays while
/// preserving bit-for-bit [VoxelRayBoundaryPolicy.orderedTouches] semantics.
final class ParallelOrderedRaycaster {
  ParallelOrderedRaycaster({
    required this.model,
    this.overlay,
    required this.dx,
    required this.dy,
    required this.dz,
    int? minX,
    int? minY,
    int? minZ,
    int? maxX,
    int? maxY,
    int? maxZ,
  }) : assert(
         overlay == null ||
             (overlay.minX == model.minX &&
                 overlay.minY == model.minY &&
                 overlay.minZ == model.minZ &&
                 overlay.maxX == model.maxX &&
                 overlay.maxY == model.maxY &&
                 overlay.maxZ == model.maxZ),
       ),
       width = model.width,
       height = model.height,
       depth = model.depth,
       originMinX = model.minX,
       originMinY = model.minY,
       originMinZ = model.minZ,
       boundMinX = minX ?? model.minX,
       boundMinY = minY ?? model.minY,
       boundMinZ = minZ ?? model.minZ,
       boundMaxX = maxX ?? model.maxX,
       boundMaxY = maxY ?? model.maxY,
       boundMaxZ = maxZ ?? model.maxZ,
       stepX = dx.abs() >= 1e-12,
       stepY = dy.abs() >= 1e-12,
       stepZ = dz.abs() >= 1e-12 {
    invDx = stepX ? 1.0 / dx : 0.0;
    invDy = stepY ? 1.0 / dy : 0.0;
    invDz = stepZ ? 1.0 / dz : 0.0;
    deltaX = invDx.abs();
    deltaY = invDy.abs();
    deltaZ = invDz.abs();
    posX = dx > 0;
    posY = dy > 0;
    posZ = dz > 0;
  }

  final VoxelGridReader model;
  final VoxelGridReader? overlay;
  final double dx, dy, dz;
  final int width, height, depth;
  final int originMinX, originMinY, originMinZ;
  final int boundMinX, boundMinY, boundMinZ;
  final int boundMaxX, boundMaxY, boundMaxZ;
  final bool stepX, stepY, stepZ;
  late final double invDx, invDy, invDz;
  late final double deltaX, deltaY, deltaZ;
  late final bool posX, posY, posZ;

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
