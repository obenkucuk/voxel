/// Standard block shapes plus [custom] sub-box compositions.
///
/// The first 26 declaration indices (`0..25`) are a binary contract with chunk
/// block tables and GPU/CPU meshers.
enum VoxelShapeKind {
  /// Full cube; faces against opaque neighbours or identical blocks cull.
  cube,

  /// Two crossed quads (grass, saplings).
  cross,

  /// Liquid volume whose top sits at 7/8 unless the same liquid is above.
  liquid,

  /// Standing torch stick with a full-bright flame on top.
  torch,

  /// Flower stem and small coloured head.
  flower,

  /// Thin panel along X at `z = 0` (door/hatch).
  panelZ,

  /// Thin panel along Z at `x = 0`.
  panelX,

  /// Torch leaning on the first opaque horizontal neighbour.
  wallTorch,

  /// Bottom half of a cube (`y = 0..0.5`).
  slab,

  /// Post that joins neighbouring fences and opaque blocks with two rails.
  fence,

  /// Stairs whose high step is on the north side (`z = 0..0.5`).
  stairsN,

  /// Stairs whose high step is on the east side (`x = 0.5..1`).
  stairsE,

  /// Stairs whose high step is on the south side (`z = 0.5..1`).
  stairsS,

  /// Stairs whose high step is on the west side (`x = 0..0.5`).
  stairsW,

  /// Wire lying on the floor (`y = 0..0.125`).
  wire,

  /// Straight rail running north-south.
  railNs,

  /// Straight rail running east-west.
  railEw,

  /// Curved rail joining north and east.
  railNe,

  /// Curved rail joining north and west.
  railNw,

  /// Curved rail joining south and east.
  railSe,

  /// Curved rail joining south and west.
  railSw,

  /// Rail rising toward the north.
  railSlopeN,

  /// Rail rising toward the east.
  railSlopeE,

  /// Rail rising toward the south.
  railSlopeS,

  /// Rail rising toward the west.
  railSlopeW,

  /// Rungs between two rails against the first opaque horizontal neighbour.
  ladder,

  /// Game- or prefab-specific box list encoded via [SubBox16].
  custom,
}

/// Single source of truth for non-cube voxel shape proportions in normalized
/// `0..1` cell space, shared across rendering, selection boxes, and collision.
abstract final class VoxelShapeSpecs {
  /// Thickness of panel blocks (`3/16`).
  static const double panelThickness = 0.1875;

  /// Top height of bottom slabs (`8/16`).
  static const double slabHeight = 0.5;

  /// Top height of floor wires and flat rails (`2/16`).
  static const double wireHeight = 0.125;

  /// Top bounding height of sloped rails (`7/8`).
  static const double railSlopeHeight = 0.875;

  /// Top height of uncovered surface liquid cells (`7/8`).
  static const double liquidTopHeight = 0.875;

  /// Minimum X/Z bound of a standing fence post (`6/16`).
  static const double fencePostMin = 0.375;

  /// Maximum X/Z bound of a standing fence post (`10/16`).
  static const double fencePostMax = 0.625;

  /// Depth of ladder geometry against its host wall.
  static const double ladderDepth = 0.12;

  /// Minimum horizontal rail coordinate of a ladder (`3/16`).
  static const double ladderRailMin = 0.1875;

  /// Maximum horizontal rail coordinate of a ladder (`13/16`).
  static const double ladderRailMax = 0.8125;

  /// Minimum X/Z bound of a standing torch.
  static const double torchMin = 0.4;

  /// Maximum X/Z bound of a standing torch.
  static const double torchMax = 0.6;

  /// Height of a standing torch.
  static const double torchHeight = 0.62;

  /// Minimum Y bound of a wall-mounted torch.
  static const double wallTorchMinY = 0.3;

  /// Maximum Y bound of a wall-mounted torch.
  static const double wallTorchMaxY = 0.85;

  /// Depth of a wall-mounted torch from its host wall.
  static const double wallTorchDepth = 0.2;

  /// Half-width of crossed-quad plants (`grass`, `saplings`).
  static const double crossHalfWidth = 0.28;

  /// Half-width of flower blossoms.
  static const double flowerHalfWidth = 0.14;

  /// Top height of flower blocks.
  static const double flowerHeight = 0.62;

  /// Deterministic jittered `(cx, cz)` cell-local center for plants and flowers
  /// at local `([lx], [y], [lz])`.
  static ({double cx, double cz}) plantCenterOffset(int lx, int y, int lz) =>
      (cx: 0.5 + ((lx * 7 + lz * 13 + y) % 5) * 0.06 - 0.12, cz: 0.5 + ((lx * 3 + lz * 11) % 5) * 0.06 - 0.12);
}

/// An axis-aligned collision box in normalized `0..1` block space (or greater,
/// e.g. `y1 = 1.5` for fence animal barriers).
final class CollisionBox {
  /// Creates an axis-aligned collision box with min `([x0], [y0], [z0])` and max `([x1], [y1], [z1])`.
  const CollisionBox(this.x0, this.y0, this.z0, this.x1, this.y1, this.z1);

  /// Full unit cell `0..1`.
  static const CollisionBox full = CollisionBox(0, 0, 0, 1, 1, 1);

  /// Bottom slab `y = 0..0.5`.
  static const CollisionBox bottomHalf = CollisionBox(0, 0, 0, 1, VoxelShapeSpecs.slabHeight, 1);

  /// Standing fence post `x = 0.375..0.625`, `y = 0..1`, `z = 0.375..0.625`.
  static const CollisionBox fencePost = CollisionBox(
    VoxelShapeSpecs.fencePostMin,
    0,
    VoxelShapeSpecs.fencePostMin,
    VoxelShapeSpecs.fencePostMax,
    1,
    VoxelShapeSpecs.fencePostMax,
  );

  /// Minimum X coordinate in cell space.
  final double x0;

  /// Minimum Y coordinate in cell space.
  final double y0;

  /// Minimum Z coordinate in cell space.
  final double z0;

  /// Maximum X coordinate in cell space.
  final double x1;

  /// Maximum Y coordinate in cell space.
  final double y1;

  /// Maximum Z coordinate in cell space.
  final double z1;

  /// Min coordinate on [axis] (`0` x, `1` y, `2` z).
  double min(int axis) => axis == 0 ? x0 : (axis == 1 ? y0 : z0);

  /// Max coordinate on [axis] (`0` x, `1` y, `2` z).
  double max(int axis) => axis == 0 ? x1 : (axis == 1 ? y1 : z1);

  /// Translates this box by integer cell coordinates into world space.
  CollisionBox shifted(int dx, int dy, int dz) => CollisionBox(x0 + dx, y0 + dy, z0 + dz, x1 + dx, y1 + dy, z1 + dz);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is CollisionBox &&
          x0 == other.x0 &&
          y0 == other.y0 &&
          z0 == other.z0 &&
          x1 == other.x1 &&
          y1 == other.y1 &&
          z1 == other.z1);

  @override
  int get hashCode => Object.hash(x0, y0, z0, x1, y1, z1);

  @override
  String toString() => 'CollisionBox($x0, $y0, $z0 .. $x1, $y1, $z1)';
}

/// Axis-aligned sub-voxel box in `1/16` grid units (`0..16` per axis).
///
/// Used both for standard procedural block geometry and compact game objects
/// (keys, locks, snake segments, blockers) without emitting full triangles per sub-face.
final class SubBox16 {
  /// Creates a sub-voxel box in `1/16` cell units (`0..16`) with an optional [colorOverride].
  const SubBox16(this.minX, this.minY, this.minZ, this.maxX, this.maxY, this.maxZ, {this.colorOverride})
    : assert(minX >= 0 && minX < maxX && maxX <= 16),
      assert(minY >= 0 && minY < maxY && maxY <= 16),
      assert(minZ >= 0 && minZ < maxZ && maxZ <= 16);

  /// Full unit cell `0..16`.
  static const SubBox16 full = SubBox16(0, 0, 0, 16, 16, 16);

  /// Creates from normalized `0..1` bounds, snapping each coordinate to `1/16`.
  factory SubBox16.fromNormalized(
    double x0,
    double y0,
    double z0,
    double x1,
    double y1,
    double z1, {
    int? colorOverride,
  }) => SubBox16(
    (x0 * 16).round().clamp(0, 15),
    (y0 * 16).round().clamp(0, 15),
    (z0 * 16).round().clamp(0, 15),
    (x1 * 16).round().clamp(1, 16),
    (y1 * 16).round().clamp(1, 16),
    (z1 * 16).round().clamp(1, 16),
    colorOverride: colorOverride,
  );

  /// Minimum X bound in `1/16` cell units (`0..15`).
  final int minX;

  /// Minimum Y bound in `1/16` cell units (`0..15`).
  final int minY;

  /// Minimum Z bound in `1/16` cell units (`0..15`).
  final int minZ;

  /// Maximum X bound in `1/16` cell units (`1..16`).
  final int maxX;

  /// Maximum Y bound in `1/16` cell units (`1..16`).
  final int maxY;

  /// Maximum Z bound in `1/16` cell units (`1..16`).
  final int maxZ;

  /// Optional packed 32-bit ARGB color override for multi-part game objects.
  final int? colorOverride;

  /// Normalized minimum X bound in `0..1`.
  double get x0 => minX / 16.0;

  /// Normalized minimum Y bound in `0..1`.
  double get y0 => minY / 16.0;

  /// Normalized minimum Z bound in `0..1`.
  double get z0 => minZ / 16.0;

  /// Normalized maximum X bound in `0..1`.
  double get x1 => maxX / 16.0;

  /// Normalized maximum Y bound in `0..1`.
  double get y1 => maxY / 16.0;

  /// Normalized maximum Z bound in `0..1`.
  double get z1 => maxZ / 16.0;

  /// Converts this sub-box into a normalized [CollisionBox].
  CollisionBox toCollisionBox() => CollisionBox(x0, y0, z0, x1, y1, z1);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is SubBox16 &&
          minX == other.minX &&
          minY == other.minY &&
          minZ == other.minZ &&
          maxX == other.maxX &&
          maxY == other.maxY &&
          maxZ == other.maxZ &&
          colorOverride == other.colorOverride);

  @override
  int get hashCode => Object.hash(minX, minY, minZ, maxX, maxY, maxZ, colorOverride);

  @override
  String toString() => 'SubBox16($minX, $minY, $minZ .. $maxX, $maxY, $maxZ)';
}

/// Visual and physical shape description for a block ID.
final class VoxelRenderShape {
  /// Creates a standard procedural render shape for [kind].
  const VoxelRenderShape.standard(this.kind) : assert(kind != VoxelShapeKind.custom), subBoxes = const [];

  /// Creates a custom render shape composed of [subBoxes].
  const VoxelRenderShape.custom(this.subBoxes) : kind = VoxelShapeKind.custom;

  /// Standard full-cube render shape.
  static const VoxelRenderShape cube = VoxelRenderShape.standard(VoxelShapeKind.cube);

  /// Standard bottom-half slab render shape.
  static const VoxelRenderShape slab = VoxelRenderShape.standard(VoxelShapeKind.slab);

  /// Procedural shape kind, or [VoxelShapeKind.custom] when defined by [subBoxes].
  final VoxelShapeKind kind;

  /// Sub-box geometry list when [kind] is [VoxelShapeKind.custom].
  final List<SubBox16> subBoxes;

  /// Static collision boxes for this shape in `0..1` cell space.
  ///
  /// Neighbour-dependent shapes (`fence`, `ladder`) return their base static
  /// approximation here (`CollisionBox.fencePost` and empty); neighbour-aware
  /// queries use `collisionBoxesAt`.
  List<CollisionBox> collisionBoxes({required bool solid}) {
    if (!solid) return const [];
    return switch (kind) {
      VoxelShapeKind.slab => const [CollisionBox.bottomHalf],
      VoxelShapeKind.fence => const [CollisionBox.fencePost],
      VoxelShapeKind.stairsN => const [
        CollisionBox.bottomHalf,
        CollisionBox(0, VoxelShapeSpecs.slabHeight, 0, 1, 1, VoxelShapeSpecs.slabHeight),
      ],
      VoxelShapeKind.stairsS => const [
        CollisionBox.bottomHalf,
        CollisionBox(0, VoxelShapeSpecs.slabHeight, VoxelShapeSpecs.slabHeight, 1, 1, 1),
      ],
      VoxelShapeKind.stairsE => const [
        CollisionBox.bottomHalf,
        CollisionBox(VoxelShapeSpecs.slabHeight, VoxelShapeSpecs.slabHeight, 0, 1, 1, 1),
      ],
      VoxelShapeKind.stairsW => const [
        CollisionBox.bottomHalf,
        CollisionBox(0, VoxelShapeSpecs.slabHeight, 0, VoxelShapeSpecs.slabHeight, 1, 1),
      ],
      VoxelShapeKind.custom => List<CollisionBox>.unmodifiable([for (final box in subBoxes) box.toCollisionBox()]),
      _ => const [CollisionBox.full],
    };
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VoxelRenderShape || kind != other.kind || subBoxes.length != other.subBoxes.length) {
      return false;
    }
    for (var i = 0; i < subBoxes.length; i++) {
      if (subBoxes[i] != other.subBoxes[i]) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(kind, Object.hashAll(subBoxes));
}

/// Static collision boxes for a standard [kind] in `0..1` cell space.
List<CollisionBox> collisionBoxesOf(VoxelShapeKind kind, {required bool solid}) =>
    VoxelRenderShape.standard(kind).collisionBoxes(solid: solid);
