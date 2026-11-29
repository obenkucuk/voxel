import '../core/voxel_model.dart';
import '../shape/rounded_box_surface.dart';
import '../shape/voxel_block_shape.dart';
import 'voxel_ray_index.dart';
import 'voxel_raycast.dart';

/// DDA through rounded or sharp voxel facades, returning the nearest surface hit.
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
  return _raycastShape(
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
  );
}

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
  VoxelRayIndex? index,
) {
  final width = model.width, height = model.height, depth = model.depth;
  final sizeX = shape.extent(width);
  final sizeY = shape.extent(height);
  final sizeZ = shape.extent(depth);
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
  final radius = shape.cornerRadius;
  var t = enter;

  while (t <= exit) {
    final probe = t + _spanProbe;
    final px = ox + dx * probe;
    final py = oy + dy * probe;
    final pz = oz + dz * probe;
    final x = (px / pitch).floor(), y = (py / pitch).floor(), z = (pz / pitch).floor();
    if (x < 0 || x >= width || y < 0 || y >= height || z < 0 || z >= depth) {
      return null;
    }
    final emptySpan = cursor?.emptySpan(x, y, z);
    final skipSize = emptySpan ?? (!model.hasChunk(VoxelModel.chunkOf(x, y, z)) ? 16 : 0);
    var nextAxis = -1;
    var next = double.infinity;
    final size = skipSize > 0 ? skipSize : 1;
    if (activeX) {
      final boundary = ((x & -size) + (dx > 0 ? size : 0)) * pitch;
      final crossing = (boundary - ox) / dx;
      if (crossing < next) {
        next = crossing;
        nextAxis = 0;
      }
    }
    if (activeY) {
      final boundary = ((y & -size) + (dy > 0 ? size : 0)) * pitch;
      final crossing = (boundary - oy) / dy;
      if (crossing < next) {
        next = crossing;
        nextAxis = 1;
      }
    }
    if (activeZ) {
      final boundary = ((z & -size) + (dz > 0 ? size : 0)) * pitch;
      final crossing = (boundary - oz) / dz;
      if (crossing < next) {
        next = crossing;
        nextAxis = 2;
      }
    }
    final end = next < exit ? next : exit;
    final occupied = skipSize == 0 && (emptySpan == 0 || model.colorAt(x, y, z) != 0);
    if (occupied) {
      _ShapeHit? facade;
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
          facade = roundedBoxSurface.intersectRay(lx, ly, lz, dx, dy, dz, radius, span.start, span.end);
        }
      }
      if (facade != null) {
        return (
          cell: (x: x, y: y, z: z),
          normal: (
            x: facade.axis == 0 ? facade.sign : 0,
            y: facade.axis == 1 ? facade.sign : 0,
            z: facade.axis == 2 ? facade.sign : 0,
          ),
        );
      }
    }
    normalAxis = nextAxis;
    if (!next.isFinite || (radius == 0 ? next > exit : next >= exit)) {
      return null;
    }
    t = next > t ? next : t + _spanProbe;
  }
  return null;
}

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
