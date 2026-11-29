import 'dart:math' as math;

import '../shape/rounded_box_surface.dart';
import '../shape/voxel_backing_junction.dart';
import '../shape/voxel_block_shape.dart';
import '../core/voxel_model.dart';
import 'voxel_raycast.dart';
import 'voxel_ray_index.dart';

/// DDA through facade and opaque joint spans, choosing the nearest surface.
/// Partial joint caps belong to an occupied support on their entry facet.
/// With [anyHit], a facade hit is sufficient: obstruction queries do not need
/// to search the backing for a nearer surface. Picking keeps the default.
/// [occluderHint] may shortcut any-hit queries after a fresh exact intersection.
VoxelHit? raycastVoxelShape(
  VoxelModel model,
  VoxelBlockShape shape,
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz, {
  double maxDistance = double.infinity,
  bool anyHit = false,
  VoxelRayIndex? index,
  VoxelCell? occluderHint,
}) {
  if (shape.cornerRadius == 0) {
    return raycastVoxels(model, ox, oy, oz, dx, dy, dz, maxDistance: maxDistance);
  }
  assert(index == null || identical(index.model, model));
  if (anyHit && occluderHint != null) {
    final hinted = _raycastRoundedHint(model, shape, occluderHint, ox, oy, oz, dx, dy, dz, maxDistance);
    if (hinted != null) return hinted;
  }
  final hit = _raycastShape(
    model,
    shape,
    ox,
    oy,
    oz,
    dx,
    dy,
    dz,
    maxDistance,
    index,
    checkBacking: shape.hasBacking && !anyHit,
  );
  // Visibility usually has an immediate facade witness. Only a facade miss
  // needs to look for a seam-only obstruction.
  if (hit != null || !anyHit || !shape.hasBacking) return hit;
  return _raycastBacking(model, shape, ox, oy, oz, dx, dy, dz, 0, maxDistance, index?.query())?.hit;
}

typedef _VoxelShapeIntersection = ({VoxelHit hit, double distance});
const _spanProbe = 1e-9;

typedef _ShapeHit = ({int axis, int sign, double distance});
typedef _AabbHit = ({double enter, double exit, int normalAxis});

_AabbHit? _intersectAabb(
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  double minX,
  double maxX,
  double minY,
  double maxY,
  double minZ,
  double maxZ,
  double enter,
  double exit, {
  double epsilon = 1e-12,
  bool inclusiveHigh = false,
  bool tieUpdatesNormal = false,
}) {
  var normalAxis = -1;

  bool stepAxis(int axis, double o, double d, double low, double high) {
    if (epsilon == 0 ? d == 0 : d.abs() < epsilon) {
      return !(o < low || (inclusiveHigh ? o > high : o >= high));
    }
    final a = (low - o) / d, b = (high - o) / d;
    final near = a < b ? a : b, far = a < b ? b : a;
    if (tieUpdatesNormal ? near >= enter : near > enter) {
      enter = near;
      normalAxis = axis;
    }
    if (far < exit) exit = far;
    return enter <= exit;
  }

  if (!stepAxis(0, ox, dx, minX, maxX)) return null;
  if (!stepAxis(1, oy, dy, minY, maxY)) return null;
  if (!stepAxis(2, oz, dz, minZ, maxZ)) return null;
  return (enter: enter, exit: exit, normalAxis: normalAxis);
}

/// A hint only proves obstruction after a fresh intersection. A miss always
/// falls back to the complete traversal; picking never uses this shortcut.
VoxelHit? _raycastRoundedHint(
  VoxelModel model,
  VoxelBlockShape shape,
  VoxelCell cell,
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  double maxDistance,
) {
  if (!(maxDistance > 0) || (dx == 0 && dy == 0 && dz == 0)) return null;
  if (model.colorAt(cell.x, cell.y, cell.z) == 0) return null;
  if (!dx.isFinite || !dy.isFinite || !dz.isFinite || !ox.isFinite || !oy.isFinite || !oz.isFinite) {
    return null;
  }
  if ((dx != 0 && dx.abs() < 1e-12) || (dy != 0 && dy.abs() < 1e-12) || (dz != 0 && dz.abs() < 1e-12)) {
    return null;
  }
  final span = _roundedCoreSpan(ox, oy, oz, dx, dy, dz, cell.x, cell.y, cell.z, shape, 0, maxDistance);
  if (span == null || span.start >= maxDistance) return null;
  final pitch = shape.pitch;
  final hit = roundedBoxSurface.intersectRay(
    ox - cell.x * pitch,
    oy - cell.y * pitch,
    oz - cell.z * pitch,
    dx,
    dy,
    dz,
    shape.cornerRadius,
    span.start,
    span.end,
  );
  if (hit == null) return null;
  return (
    cell: cell,
    normal: (x: hit.axis == 0 ? hit.sign : 0, y: hit.axis == 1 ? hit.sign : 0, z: hit.axis == 2 ? hit.sign : 0),
  );
}

VoxelHit? _raycastShape(
  VoxelModel model,
  VoxelBlockShape shape,
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  double maxDistance,
  VoxelRayIndex? index, {
  required bool checkBacking,
}) {
  final width = model.width, height = model.height, depth = model.depth;
  final sizeX = shape.extent(width);
  final sizeY = shape.extent(height);
  final sizeZ = shape.extent(depth);
  // Only cubes occupy the facade; near-parallel axes keep the subcell threshold.
  var cellGrid = shape.cornerRadius > 0;
  final activeX = dx.abs() >= 1e-12;
  final activeY = dy.abs() >= 1e-12;
  final activeZ = dz.abs() >= 1e-12;
  if ((!activeX && dx != 0) || (!activeY && dy != 0) || (!activeZ && dz != 0)) {
    cellGrid = false;
  }

  final boundsHit = _intersectAabb(ox, oy, oz, dx, dy, dz, 0, sizeX, 0, sizeY, 0, sizeZ, 0.0, maxDistance);
  if (boundsHit == null || !boundsHit.exit.isFinite || boundsHit.exit < 0) {
    return null;
  }
  final enter = boundsHit.enter;
  final exit = boundsHit.exit;
  var normalAxis = boundsHit.normalAxis;

  final cursor = cellGrid ? index?.query() : null;
  final pitch = shape.pitch;
  final backed = shape.hasBacking;
  final radius = shape.cornerRadius;
  _VoxelShapeIntersection? boundaryHit;
  var t = enter;

  final backingStart = enter;
  while (t <= exit) {
    final probe = t + _spanProbe;
    final px = ox + dx * probe;
    final py = oy + dy * probe;
    final pz = oz + dz * probe;
    final x = (px / pitch).floor(), y = (py / pitch).floor(), z = (pz / pitch).floor();
    final qx = x * 2 + (!cellGrid && px - x * pitch >= 1 ? 1 : 0);
    final qy = y * 2 + (!cellGrid && py - y * pitch >= 1 ? 1 : 0);
    final qz = z * 2 + (!cellGrid && pz - z * pitch >= 1 ? 1 : 0);
    if (x < 0 || x >= width || y < 0 || y >= height || z < 0 || z >= depth) {
      return boundaryHit?.hit;
    }
    final emptySpan = cursor?.emptySpan(x, y, z);
    final skipSize = emptySpan ?? (!model.hasChunk(VoxelModel.chunkOf(x, y, z)) ? 16 : 0);
    var nextAxis = -1;
    var next = double.infinity;
    final size = skipSize > 0 ? skipSize : 1;
    final coarse = cellGrid || skipSize > 0;
    if (activeX) {
      final boundary = coarse ? ((x & -size) + (dx > 0 ? size : 0)) * pitch : shape.boundary(qx + (dx > 0 ? 1 : 0));
      final crossing = (boundary - ox) / dx;
      if (crossing < next) {
        next = crossing;
        nextAxis = 0;
      }
    }
    if (activeY) {
      final boundary = coarse ? ((y & -size) + (dy > 0 ? size : 0)) * pitch : shape.boundary(qy + (dy > 0 ? 1 : 0));
      final crossing = (boundary - oy) / dy;
      if (crossing < next) {
        next = crossing;
        nextAxis = 1;
      }
    }
    if (activeZ) {
      final boundary = coarse ? ((z & -size) + (dz > 0 ? size : 0)) * pitch : shape.boundary(qz + (dz > 0 ? 1 : 0));
      final crossing = (boundary - oz) / dz;
      if (crossing < next) {
        next = crossing;
        nextAxis = 2;
      }
    }
    final end = next < exit ? next : exit;
    final gaps = (qx & 1) + (qy & 1) + (qz & 1);
    final occupied = skipSize == 0 && (emptySpan == 0 || model.colorAt(x, y, z) != 0);
    _ShapeHit? facade;
    if (occupied &&
        (gaps == 0 || ((radius == 0 || (!backed && gaps == 1)) && shape.colorAtSubcell(model, qx, qy, qz) != 0))) {
      if (radius == 0) {
        final direction = switch (normalAxis) {
          0 => dx,
          1 => dy,
          2 => dz,
          _ => -1.0,
        };
        facade = (axis: normalAxis < 0 ? 1 : normalAxis, sign: direction > 0 ? -1 : 1, distance: t);
      } else {
        final span = cellGrid ? _roundedCoreSpan(ox, oy, oz, dx, dy, dz, x, y, z, shape, t, end) : (start: t, end: end);
        if (span != null) {
          final lx = ox - x * pitch, ly = oy - y * pitch, lz = oz - z * pitch;
          facade = gaps == 0
              ? roundedBoxSurface.intersectRay(lx, ly, lz, dx, dy, dz, radius, span.start, span.end)
              : _bridgeHit(lx, ly, lz, dx, dy, dz, qx, qy, qz, shape, span.start, span.end);
        }
      }
    }
    final facadeHit = facade == null
        ? null
        : (
            cell: (x: x, y: y, z: z),
            normal: (
              x: facade.axis == 0 ? facade.sign : 0,
              y: facade.axis == 1 ? facade.sign : 0,
              z: facade.axis == 2 ? facade.sign : 0,
            ),
          );
    if (!checkBacking) {
      if (facadeHit != null) return facadeHit;
    } else {
      // At a shared boundary the facade wins an equal-distance tie.
      if (boundaryHit != null) {
        return facade != null && facade.distance <= boundaryHit.distance ? facadeHit : boundaryHit.hit;
      }
      final limit = facade?.distance ?? end;
      if (limit >= backingStart &&
          (facade == null || limit > t) &&
          (occupied ||
              (cursor == null || cursor.mayContainCap(x, y, z, size)) &&
                  _mayContainCap(
                    x,
                    y,
                    z,
                    skipSize > 0 ? skipSize : 1,
                    pitch,
                    shape.backingInset,
                    ox + dx * t,
                    oy + dy * t,
                    oz + dz * t,
                    ox + dx * limit,
                    oy + dy * limit,
                    oz + dz * limit,
                  ))) {
        final backing = _raycastBacking(
          model,
          shape,
          ox,
          oy,
          oz,
          dx,
          dy,
          dz,
          // Let the backing DDA cross the pitch boundary itself. Starting
          // exactly there can lose its entry normal or a coincident cap.
          math.max(0, t - 2 * _spanProbe),
          limit,
          cursor,
        );
        if (backing != null && (facade == null || backing.distance < facade.distance)) {
          if (backing.distance < next || next >= exit) return backing.hit;
          boundaryHit = backing;
        }
      }
      if (facadeHit != null) return facadeHit;
    }
    normalAxis = nextAxis;
    if (!next.isFinite || (radius == 0 ? next > exit : next >= exit)) {
      return boundaryHit?.hit;
    }
    // Normally next > t. The fallback only handles a boundary rounded back
    // onto the preceding span by floating-point arithmetic.
    t = next > t ? next : t + _spanProbe;
  }
  return boundaryHit?.hit;
}

// A joint touching just one outer face of an empty block has support only
// on the opposite plane. Such a mask cannot form a solid or a cap.
bool _mayContainCap(
  int x,
  int y,
  int z,
  int size,
  double pitch,
  double inset,
  double sx,
  double sy,
  double sz,
  double ex,
  double ey,
  double ez,
) {
  // Find the fraction of this segment inside each axis's safe interior.
  // Two axes can be in the joint simultaneously only if their two interior
  // intervals together fail to cover [0, 1].
  (double, double) interior(int cell, double start, double end) {
    final base = cell & -size;
    final lo = base * pitch + inset + _spanProbe, hi = (base + size - 1) * pitch + 1 - inset - 1e-9;
    final delta = end - start;
    if (delta == 0) return start > lo && start < hi ? (-1, 2) : (2, 2);
    final a = (lo - start) / delta, b = (hi - start) / delta;
    return delta > 0 ? (a, b) : (b, a);
  }

  bool exposed((double, double) a, (double, double) b) {
    return (a.$1 >= 0 && b.$1 >= 0) ||
        (a.$2 <= 1 && b.$2 <= 1) ||
        (b.$1 >= 0 && a.$2 <= 1 && a.$2 <= b.$1) ||
        (a.$1 >= 0 && b.$2 <= 1 && b.$2 <= a.$1);
  }

  final ix = interior(x, sx, ex), iy = interior(y, sy, ey);
  if (exposed(ix, iy)) return true;
  final iz = interior(z, sz, ez);
  return exposed(ix, iz) || exposed(iy, iz);
}

/// Restore the original fine grid's half-open core interval only when a
/// pitch cell is occupied. In particular, starting on an outgoing cube face
/// must not manufacture a zero-distance hit in the following filler span.
({double start, double end})? _roundedCoreSpan(
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  int cx,
  int cy,
  int cz,
  VoxelBlockShape shape,
  double start,
  double end,
) {
  final pitch = shape.pitch;
  final lowX = cx * pitch, lowY = cy * pitch, lowZ = cz * pitch;
  final span = _intersectAabb(
    ox,
    oy,
    oz,
    dx,
    dy,
    dz,
    lowX,
    lowX + 1,
    lowY,
    lowY + 1,
    lowZ,
    lowZ + 1,
    start,
    end,
    epsilon: 0,
  );
  if (span == null) return null;

  final probe = span.enter + _spanProbe;
  if (shape.subcellAt(ox + dx * probe) != cx * 2 ||
      shape.subcellAt(oy + dy * probe) != cy * 2 ||
      shape.subcellAt(oz + dz * probe) != cz * 2) {
    return null;
  }
  return (start: span.enter, end: span.exit);
}

_ShapeHit? _bridgeHit(
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  int qx,
  int qy,
  int qz,
  VoxelBlockShape shape,
  double start,
  double end,
) {
  final r = shape.cornerRadius;
  final pitch = shape.pitch;
  final hit = _intersectAabb(
    ox,
    oy,
    oz,
    dx,
    dy,
    dz,
    qx.isOdd ? 1.0 : r,
    qx.isOdd ? pitch : 1.0 - r,
    qy.isOdd ? 1.0 : r,
    qy.isOdd ? pitch : 1.0 - r,
    qz.isOdd ? 1.0 : r,
    qz.isOdd ? pitch : 1.0 - r,
    start,
    end,
    inclusiveHigh: true,
    tieUpdatesNormal: true,
  );
  if (hit == null) return null;

  if (hit.normalAxis < 0) return (axis: 1, sign: 1, distance: hit.enter);
  final d = hit.normalAxis == 0
      ? dx
      : hit.normalAxis == 1
      ? dy
      : dz;
  return (axis: hit.normalAxis, sign: d > 0 ? -1 : 1, distance: hit.enter);
}

/// Intersect recessed joint spans only within the supplied ray interval.
_VoxelShapeIntersection? _raycastBacking(
  VoxelModel model,
  VoxelBlockShape shape,
  double ox,
  double oy,
  double oz,
  double dx,
  double dy,
  double dz,
  double minDistance,
  double maxDistance,
  VoxelRayCursor? cursor,
) {
  final width = model.width, height = model.height, depth = model.depth;
  final low = shape.backingInset;
  final highX = shape.extent(width) - low;
  final highY = shape.extent(height) - low;
  final highZ = shape.extent(depth) - low;
  final activeX = dx.abs() >= 1e-12;
  final activeY = dy.abs() >= 1e-12;
  final activeZ = dz.abs() >= 1e-12;

  final boundsHit = _intersectAabb(ox, oy, oz, dx, dy, dz, low, highX, low, highY, low, highZ, 0.0, maxDistance);
  if (boundsHit == null) return null;
  var enter = boundsHit.enter;
  final exit = boundsHit.exit;
  var normalAxis = boundsHit.normalAxis;
  if (minDistance > enter) {
    enter = minDistance;
    normalAxis = -1;
  }
  if (enter > exit || !exit.isFinite || exit < 0) return null;

  final pitch = shape.pitch;
  final oneMinusInset = 1.0 - low;

  bool isOccupied(int cx, int cy, int cz) => model.colorAt(cx, cy, cz) != 0;

  var t = enter;

  while (t <= exit) {
    final probe = t + _spanProbe;
    final px = ox + dx * probe;
    final py = oy + dy * probe;
    final pz = oz + dz * probe;
    final x = ((px - low) / pitch).floor();
    final y = ((py - low) / pitch).floor();
    final z = ((pz - low) / pitch).floor();
    if (x < 0 || x >= width || y < 0 || y >= height || z < 0 || z >= depth) {
      return null;
    }
    final qx = x * 2 + (px - x * pitch >= oneMinusInset ? 1 : 0);
    final qy = y * 2 + (py - y * pitch >= oneMinusInset ? 1 : 0);
    final qz = z * 2 + (pz - z * pitch >= oneMinusInset ? 1 : 0);

    // A partial junction may be supported outside its lower source region.
    // Stop empty-region skips before its outer layer of grown joints.
    var skipSize =
        cursor?.emptySpan(x, y, z) ?? (((qx | qy | qz) & 1) == 0 && !model.hasChunk(VoxelModel.chunkOf(x, y, z)) ? 16 : 0);
    if (skipSize > 0) {
      // Only skip the interior of an empty region. Its last grown joint can
      // still have positive-neighbor support outside the empty source region.
      final last = skipSize - 1;
      if ((qx.isOdd && (x & last) == last) || (qy.isOdd && (y & last) == last) || (qz.isOdd && (z & last) == last)) {
        skipSize = 0;
      }
    }

    var next = double.infinity;
    var nextAxis = -1;
    if (activeX) {
      final bx = skipSize > 1
          ? shape.backingBoundary(dx > 0 ? ((x & -skipSize) + skipSize) * 2 - 1 : (x & -skipSize) * 2)
          : shape.backingBoundary(qx + (dx > 0 ? 1 : 0));
      final crossing = (bx - ox) / dx;
      if (crossing < next) {
        next = crossing;
        nextAxis = 0;
      }
    }
    if (activeY) {
      final by = skipSize > 1
          ? shape.backingBoundary(dy > 0 ? ((y & -skipSize) + skipSize) * 2 - 1 : (y & -skipSize) * 2)
          : shape.backingBoundary(qy + (dy > 0 ? 1 : 0));
      final crossing = (by - oy) / dy;
      if (crossing < next) {
        next = crossing;
        nextAxis = 1;
      }
    }
    if (activeZ) {
      final bz = skipSize > 1
          ? shape.backingBoundary(dz > 0 ? ((z & -skipSize) + skipSize) * 2 - 1 : (z & -skipSize) * 2)
          : shape.backingBoundary(qz + (dz > 0 ? 1 : 0));
      final crossing = (bz - oz) / dz;
      if (crossing < next) {
        next = crossing;
        nextAxis = 2;
      }
    }

    if (skipSize == 0) {
      final supports = cursor?.localSupportMask(qx, qy, qz);
      if (supports != null ? supports == 255 : shape.colorAtSubcell(model, qx, qy, qz) != 0) {
        final nx = normalAxis == 0 ? (dx > 0 ? -1 : 1) : 0;
        final ny = normalAxis == 1 ? (dy > 0 ? -1 : 1) : (normalAxis < 0 ? 1 : 0);
        final nz = normalAxis == 2 ? (dz > 0 ? -1 : 1) : 0;
        return (hit: (cell: (x: x, y: y, z: z), normal: (x: nx, y: ny, z: nz)), distance: t);
      }
      final jointAxes = (qx & 1) + (qy & 1) + (qz & 1);
      final mask = jointAxes < 2 ? 0 : supports ?? backingJunctionMask(qx, qy, qz, isOccupied);
      final junction = mask == 0 ? null : backingJunctionTemplate(mask);
      if (junction != null) {
        final lx = shape.backingBoundary(qx), ly = shape.backingBoundary(qy), lz = shape.backingBoundary(qz);
        final wx = shape.backingBoundary(qx + 1) - lx,
            wy = shape.backingBoundary(qy + 1) - ly,
            wz = shape.backingBoundary(qz + 1) - lz;
        final hit = junction.intersectRay(
          (ox - lx) / wx,
          (oy - ly) / wy,
          (oz - lz) / wz,
          dx / wx,
          dy / wy,
          dz / wz,
          t,
          next < exit ? next : exit,
        );
        if (hit != null) {
          var axis = 0;
          var bestAbs = (hit.normal[0] / wx).abs();
          final abs1 = (hit.normal[1] / wy).abs();
          if (abs1 > bestAbs) {
            bestAbs = abs1;
            axis = 1;
          }
          if ((hit.normal[2] / wz).abs() > bestAbs) {
            axis = 2;
          }
          final sign = hit.normal[axis] < 0 ? -1 : 1;
          // Attribute a cap to an occupied corner of its entry facet. The
          // first occupied corner can lie behind that facet (an inner cube).
          var source = 0;
          var bestSupport = double.negativeInfinity;
          for (var corner = 0; corner < 8; corner++) {
            if (mask & (1 << corner) == 0) continue;
            final support =
                hit.normal[0] * (corner & 1) + hit.normal[1] * ((corner >> 1) & 1) + hit.normal[2] * ((corner >> 2) & 1);
            if (support > bestSupport + 1e-10) {
              bestSupport = support;
              source = corner;
            }
          }
          return (
            hit: (
              cell: (
                x: x + (qx.isOdd ? source & 1 : 0),
                y: y + (qy.isOdd ? (source >> 1) & 1 : 0),
                z: z + (qz.isOdd ? (source >> 2) & 1 : 0),
              ),
              normal: (x: axis == 0 ? sign : 0, y: axis == 1 ? sign : 0, z: axis == 2 ? sign : 0),
            ),
            distance: hit.distance,
          );
        }
      }
    }
    // Record the normal at the next entered span only after testing this
    // span's partial hull, whose own facet can be the nearest surface.
    normalAxis = nextAxis;
    if (!next.isFinite || next > exit) return null;
    t = next > t ? next : t + _spanProbe;
  }
  return null;
}
