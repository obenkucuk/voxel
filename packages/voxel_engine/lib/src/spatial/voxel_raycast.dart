import 'dart:math' as math;

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';

/// Hit result pairing the intersected voxel `cell` with its entered face `normal`.
typedef VoxelHit = ({VoxelCell cell, VoxelCell normal});

/// Whether a ray visits cells touched only at an edge or corner.
enum VoxelRayBoundaryPolicy {
  /// Advances strictly into cell interiors, skipping grazing edge or corner touches.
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
  final stepX = dx.abs() >= 1e-12;
  final stepY = dy.abs() >= 1e-12;
  final stepZ = dz.abs() >= 1e-12;
  final invDx = stepX ? 1.0 / dx : 0.0;
  final invDy = stepY ? 1.0 / dy : 0.0;
  final invDz = stepZ ? 1.0 / dz : 0.0;

  // X slab
  if (!stepX) {
    if (ox < minX || ox >= maxX) return null;
  } else {
    final a = (minX - ox) * invDx, b = (maxX - ox) * invDx;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (near > enter) {
      enter = near;
      enterAxis = 0;
    }
    if (far < exit) exit = far;
    if (enter > exit) return null;
  }

  // Y slab
  if (!stepY) {
    if (oy < minY || oy >= maxY) return null;
  } else {
    final a = (minY - oy) * invDy, b = (maxY - oy) * invDy;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (near > enter) {
      enter = near;
      enterAxis = 1;
    }
    if (far < exit) exit = far;
    if (enter > exit) return null;
  }

  // Z slab
  if (!stepZ) {
    if (oz < minZ || oz >= maxZ) return null;
  } else {
    final a = (minZ - oz) * invDz, b = (maxZ - oz) * invDz;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (near > enter) {
      enter = near;
      enterAxis = 2;
    }
    if (far < exit) exit = far;
    if (enter > exit) return null;
  }

  if (!exit.isFinite || exit < 0) return null;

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
  VoxelChunkOccupancy? cachedChunkOcc, cachedOverlayOcc;
  var cachedChunkSolid = false, cachedOverlaySolid = false;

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
      cachedChunkOcc = cachedChunk?.occupancy;
      cachedChunkSolid = cachedChunk != null && cachedChunkOcc == null && cachedChunk.isFullySolid;
      cachedOverlay = overlay?.chunkAt(cx, cy, cz);
      cachedOverlayOcc = cachedOverlay?.occupancy;
      cachedOverlaySolid = cachedOverlay != null && cachedOverlayOcc == null && cachedOverlay.isFullySolid;
    }
    final chunk = cachedChunk;
    final overlayChunk = cachedOverlay;
    var hit = cachedChunkSolid || cachedOverlaySolid;
    if (!hit && (chunk != null || overlayChunk != null)) {
      final local = VoxelModel.localIndex(x, y, z);
      hit =
          (cachedChunkOcc != null
              ? (cachedChunkOcc.cells[local >> 5] & (1 << (local & 31))) != 0
              : (chunk?.get(local) ?? 0) != 0) ||
          (cachedOverlayOcc != null
              ? (cachedOverlayOcc.cells[local >> 5] & (1 << (local & 31))) != 0
              : (overlayChunk?.get(local) ?? 0) != 0);
    }
    if (hit) {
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
