import 'dart:math' as math;

import 'package:vector_math/vector_math.dart';

import '../core/ivec3.dart';
import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';
import '../shape/block_collision.dart';

/// Swept axis-aligned bounding box anchored at the feet and resolved against
/// world [CollisionBox] geometry one axis at a time (`x`, `z`, `y`).
class VoxelBody {
  /// Separation margin kept from contacted faces so resting bodies do not overlap.
  static const double skin = 0.001;

  /// Vertical height to climb a slab or low stair step.
  static const double halfStep = 0.52;

  /// Vertical height to climb a full block step.
  static const double fullStep = 1.02;

  /// Downward acceleration in air, in cells per second squared.
  double gravity = 26.0;

  /// Downward acceleration in non-wading liquids (sink speed capped at 3).
  double liquidGravity = 4.0;

  /// Center of the body's feet in world cell coordinates.
  Vector3 position = Vector3.zero();

  /// Half-width along `x` and `z`.
  double halfWidth = 0.3;

  /// Total height above [position].
  double height = 1.75;

  /// Linear velocity in cells per second.
  Vector3 velocity = Vector3.zero();

  /// Whether the body is currently resting on a solid surface below.
  bool onFloor = false;

  /// Whether any fluid probe on this body is submerged in liquid.
  bool inLiquid = false;

  /// Whether the head probe is submerged in liquid.
  bool headInLiquid = false;

  /// Whether horizontal motion was blocked by a wall during the last [move].
  bool hitWall = false;

  /// True when standing on a floor while in shallow liquid.
  bool get wading => inLiquid && onFloor && !headInLiquid;

  /// Liquid kind at the feet probe (`position.y + 0.3`), or [VoxelBlockDef.noLiquid].
  int feetLiquid = VoxelBlockDef.noLiquid;

  /// Liquid kind at the head probe (`position.y + height - 0.15`), or [VoxelBlockDef.noLiquid].
  int headLiquid = VoxelBlockDef.noLiquid;

  /// World block query interface bound via [setup].
  late VoxelQuery query;

  /// Whether collision resolution is bypassed during [move].
  bool noclip = false;

  /// When true, fences collide at [fenceBarrierHeight] (`1.5` cells tall).
  bool fenceBarrier = false;

  /// When true, `y < 0` acts as solid bedrock below the world floor.
  bool solidFloorBelowZero = true;

  Vector3 _blocked = Vector3.zero();

  /// Binds this body to [q] with horizontal [halfWidth] and vertical [height].
  void setup(VoxelQuery q, double halfWidth, double height) {
    query = q;
    this.halfWidth = halfWidth;
    this.height = height;
  }

  /// World-space center of the body box.
  Vector3 centre() => position + Vector3(0, height * 0.5, 0);

  /// Ray entry parameter against the body's AABB grown by [inflate], or `-1.0`
  /// on miss (`0.0` when [origin] starts inside).
  double rayDistance(Vector3 origin, Vector3 direction, [double inflate = 0.0]) {
    final mn = position - Vector3(halfWidth + inflate, inflate, halfWidth + inflate);
    final mx = position + Vector3(halfWidth + inflate, height + inflate, halfWidth + inflate);
    var near = double.negativeInfinity;
    var far = double.infinity;
    for (var axis = 0; axis < 3; axis++) {
      final d = direction[axis];
      final inv = d != 0.0 ? 1.0 / d : double.infinity;
      final a = (mn[axis] - origin[axis]) * inv;
      final b = (mx[axis] - origin[axis]) * inv;
      final lo = a < b ? a : b;
      final hi = a > b ? a : b;
      if (lo > near) near = lo;
      if (hi < far) far = hi;
    }
    if (far < near || far < 0.0) return -1.0;
    return near > 0.0 ? near : 0.0;
  }

  /// Integrates gravity for [dt] seconds into [velocity.y].
  void applyGravity(double dt) {
    if (inLiquid && !wading) {
      velocity.y = (velocity.y - liquidGravity * dt).clamp(-3.0, double.infinity);
    } else {
      velocity.y -= gravity * dt;
    }
  }

  /// Sweeps by [velocity] over [dt] seconds along `x`, `z`, then `y`, clamping
  /// flush against any collided boxes and zeroing blocked velocity components.
  void move(double dt) {
    if (!dt.isFinite || dt <= 0.0) return;
    hitWall = false;
    _blocked = Vector3.zero();
    if (noclip) {
      position = position + velocity * dt;
      onFloor = false;
      _senseFluids();
      return;
    }
    final maxDisp = math.max((velocity.x * dt).abs(), math.max((velocity.y * dt).abs(), (velocity.z * dt).abs()));
    final steps = maxDisp > 0.125 ? (maxDisp / 0.125).ceil().clamp(1, 64) : 1;
    final stepDt = dt / steps;
    final next = position.clone();
    var landedThisMove = false;
    for (var step = 0; step < steps; step++) {
      final from = next.clone();
      next.x += velocity.x * stepDt;
      var hit = _solidBoxesAt(next, escape: from);
      if (hit.isNotEmpty) {
        next.x = _resolveAxis(hit, 0, velocity.x > 0.0);
        _blocked.x = velocity.x > 0.0 ? 1.0 : -1.0;
        velocity.x = 0.0;
        hitWall = true;
      }
      next.z += velocity.z * stepDt;
      hit = _solidBoxesAt(next, escape: from);
      if (hit.isNotEmpty) {
        next.z = _resolveAxis(hit, 2, velocity.z > 0.0);
        _blocked.z = velocity.z > 0.0 ? 1.0 : -1.0;
        velocity.z = 0.0;
        hitWall = true;
      }
      onFloor = false;
      next.y += velocity.y * stepDt;
      hit = _solidBoxesAt(next, escape: from, vertical: true);
      if (hit.isNotEmpty) {
        if (velocity.y > 0.0) {
          next.y = _resolveAxis(hit, 1, true);
        } else {
          next.y = _resolveAxis(hit, 1, false);
          onFloor = true;
          landedThisMove = true;
        }
        velocity.y = 0.0;
      } else if (landedThisMove && velocity.y == 0.0) {
        onFloor = _solidBoxesAt(
          next + Vector3(0.0, -skin * 3.0, 0.0),
          firstOnly: true,
          escape: from,
          vertical: true,
        ).isNotEmpty;
        if (!onFloor) landedThisMove = false;
      }
      if (velocity.length2 == 0.0 && onFloor) break;
    }
    position = next;
    _senseFluids();
  }

  double _resolveAxis(List<CollisionBox> hit, int axis, bool positive) {
    final extent = axis == 1 ? height : halfWidth;
    if (positive) {
      var face = double.infinity;
      for (final box in hit) {
        face = math.min(face, box.min(axis));
      }
      return face - extent - skin;
    }
    var face = double.negativeInfinity;
    for (final box in hit) {
      face = math.max(face, box.max(axis));
    }
    return face + skin + (axis == 1 ? 0.0 : extent);
  }

  void _senseFluids() {
    final feetId = query.getBlockXYZ(position.x.floor(), (position.y + 0.3).floor(), position.z.floor());
    final headId = query.getBlockXYZ(position.x.floor(), (position.y + height - 0.15).floor(), position.z.floor());
    final t = query.table;
    feetLiquid = t.liquidKind(feetId);
    headLiquid = t.liquidKind(headId);
    headInLiquid = t.isLiquid(headId);
    final soleId = query.getBlockXYZ(position.x.floor(), (position.y + 0.02).floor(), position.z.floor());
    final wet = t.isLiquid(feetId) || headInLiquid;
    inLiquid = inLiquid ? (wet || t.isLiquid(soleId)) : wet;
  }

  /// Required jump/step lift (`halfStep`, `fullStep`, or `0.0`) after hitting a
  /// step while grounded.
  double stepAhead({bool fullBlock = true}) {
    if (!hitWall || !onFloor) return 0.0;
    if (stepFits(halfStep)) return halfStep;
    if (fullBlock && stepFits(fullStep)) return fullStep;
    return 0.0;
  }

  /// Whether lifting the body by [lift] clears both its current column and a
  /// small nudge toward the wall that stopped [move].
  bool stepFits(double lift) {
    final up = position + Vector3(0, lift, 0);
    return !_overlapsSolid(up) && !_overlapsSolid(up + _blocked * 0.05);
  }

  /// Whether this body overlaps cell [b] (axis-aligned cell test).
  bool overlapsBlock(IVec3 b) =>
      b.x < position.x + halfWidth &&
      b.x + 1.0 > position.x - halfWidth &&
      b.y < position.y + height &&
      b.y + 1.0 > position.y &&
      b.z < position.z + halfWidth &&
      b.z + 1.0 > position.z - halfWidth;

  bool _overlapsSolid(Vector3 at) => _solidBoxesAt(at, firstOnly: true).isNotEmpty;

  List<CollisionBox> _solidBoxesAt(Vector3 at, {bool firstOnly = false, Vector3? escape, bool vertical = false}) {
    final out = <CollisionBox>[];
    final bx0 = at.x - halfWidth + skin;
    final bx1 = at.x + halfWidth - skin;
    final by0 = at.y + skin;
    final by1 = at.y + height - skin;
    final bz0 = at.z - halfWidth + skin;
    final bz1 = at.z + halfWidth - skin;
    final minX = bx0.floor();
    final maxX = bx1.floor();
    final minY = by0.floor() - 1;
    final maxY = by1.floor();
    final minZ = bz0.floor();
    final maxZ = bz1.floor();
    for (var y = minY; y <= maxY; y++) {
      for (var z = minZ; z <= maxZ; z++) {
        for (var x = minX; x <= maxX; x++) {
          final boxes = (solidFloorBelowZero && y < 0)
              ? const [CollisionBox.full]
              : collisionBoxesAt(query, x, y, z, fenceBarrier: fenceBarrier);
          for (final box in boxes) {
            final p = box.shifted(x, y, z);
            if (p.x0 < bx1 && p.x1 > bx0 && p.y0 < by1 && p.y1 > by0 && p.z0 < bz1 && p.z1 > bz0) {
              if (escape != null && _overlaps(p, escape) && (!vertical || _beside(p, escape))) continue;
              out.add(p);
              if (firstOnly) return out;
            }
          }
        }
      }
    }
    return out;
  }

  bool _overlaps(CollisionBox p, Vector3 at) =>
      p.x0 < at.x + halfWidth - skin &&
      p.x1 > at.x - halfWidth + skin &&
      p.y0 < at.y + height - skin &&
      p.y1 > at.y + skin &&
      p.z0 < at.z + halfWidth - skin &&
      p.z1 > at.z - halfWidth + skin;

  bool _beside(CollisionBox p, Vector3 at) {
    final side = math.min(
      math.min(p.x1 - (at.x - halfWidth), at.x + halfWidth - p.x0),
      math.min(p.z1 - (at.z - halfWidth), at.z + halfWidth - p.z0),
    );
    final vertical = math.min(p.y1 - at.y, at.y + height - p.y0);
    return side < vertical;
  }

  /// Whether a solid block sits directly in front of the body in [direction].
  bool wallAhead(Vector3 direction) {
    final probe = position + direction.normalized() * (halfWidth + 0.35);
    for (final dy in [0.0, 1.0, height - 0.2]) {
      if (_solidCell(probe.x.floor(), (position.y + dy).floor(), probe.z.floor())) return true;
    }
    return false;
  }

  bool _solidCell(int x, int y, int z) =>
      (solidFloorBelowZero && y < 0) || query.table.isSolid(query.getBlockXYZ(x, y, z));
}
