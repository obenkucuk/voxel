import 'dart:math' as math;
import 'dart:typed_data';

import 'voxel_render_shape.dart';

/// Engine-level description of a single byte-indexed block ID (`0..254`).
///
/// Gameplay semantics (tool affinity, drops, game rules) live outside the engine.
class VoxelBlockDef {
  /// Defines a block with linear RGBA color components in `0..1`.
  const VoxelBlockDef({
    required this.shape,
    required this.solid,
    required this.opaque,
    required this.r,
    required this.g,
    required this.b,
    this.a = 1.0,
    this.emission = 0,
    this.liquidKind = noLiquid,
    this.liquidSource = false,
    this.customRenderShape,
  }) : assert(customRenderShape == null || shape == VoxelShapeKind.custom);

  /// Sentinel [liquidKind] indicating a non-liquid block.
  static const int noLiquid = -1;

  /// Procedural or [VoxelShapeKind.custom] render shape.
  final VoxelShapeKind shape;

  /// Optional custom sub-box geometry when [shape] is [VoxelShapeKind.custom].
  final VoxelRenderShape? customRenderShape;

  /// Whether bodies collide with this block.
  final bool solid;

  /// Whether this block occludes adjacent faces and attenuates light.
  final bool opaque;

  /// Linear red channel in `0..1`.
  final double r;

  /// Linear green channel in `0..1`.
  final double g;

  /// Linear blue channel in `0..1`.
  final double b;

  /// Alpha channel in `0..1`; values below `1.0` render in the transparent pass.
  final double a;

  /// Emitted light level (`0..15`).
  final int emission;

  /// Game liquid category index (water, lava, ...), or [noLiquid].
  final int liquidKind;

  /// Whether this block is a liquid source rather than flowing liquid.
  final bool liquidSource;

  /// Effective [VoxelRenderShape] for this block.
  VoxelRenderShape get renderShape => customRenderShape ?? VoxelRenderShape.standard(shape);
}

/// Read-only world block query contract for collision, raycasting, and physics.
abstract interface class VoxelQuery {
  /// Block ID metadata table for this world.
  VoxelBlockTable get table;

  /// Block ID at world cell `([x], [y], [z])`; returns air (`0`) when unloaded.
  int getBlockXYZ(int x, int y, int z);
}

/// Immutable, isolate-friendly block ID table (`1..255` entries, `0` = air, IDs `0..254`).
///
/// Exposes flat typed arrays ([palette], [srgb24], [shapes], [opaque], [solid],
/// [emission], [liquidKinds]) that workers and meshers read without Dart object
/// chasing.
class VoxelBlockTable {
  /// Creates an immutable block table from `1..255` ordered [defs], where index `0` is air (`0..254`).
  VoxelBlockTable(List<VoxelBlockDef> defs)
    : _defs = List.unmodifiable(defs),
      _renderShapes = List.unmodifiable([for (final d in defs) d.renderShape]),
      _boxes = List.unmodifiable([for (final d in defs) d.renderShape.collisionBoxes(solid: d.solid)]),
      palette = Float32List(defs.length * 4),
      srgb24 = Uint32List(defs.length),
      shapes = Uint8List.fromList([for (final d in defs) d.shape.index]),
      opaque = Uint8List.fromList([for (final d in defs) d.opaque ? 1 : 0]),
      solid = Uint8List.fromList([for (final d in defs) d.solid ? 1 : 0]),
      emission = Uint8List.fromList([for (final d in defs) d.emission]),
      liquidKinds = Int16List.fromList([for (final d in defs) d.liquidKind]) {
    if (defs.isEmpty || defs.length > maxDefinitions) {
      throw ArgumentError.value(
        defs.length,
        'defs',
        'Expected 1..$maxDefinitions block definitions (0..254; ID 255 is reserved).',
      );
    }
    final first = defs[air];
    if (first.solid || first.opaque || first.emission != 0 || first.liquidKind != VoxelBlockDef.noLiquid) {
      throw ArgumentError('Block 0 must be air (non-solid, non-opaque, 0 emission, no liquid).');
    }
    for (var i = 0; i < defs.length; i++) {
      final d = defs[i];
      if (d.emission < 0 || d.emission > 15) {
        throw ArgumentError.value(d.emission, 'defs[$i].emission', 'Emission must be in 0..15.');
      }
      if (d.liquidSource && d.liquidKind == VoxelBlockDef.noLiquid) {
        throw ArgumentError('defs[$i] is marked liquidSource without a liquidKind.');
      }
      if (d.shape == VoxelShapeKind.custom && d.renderShape.subBoxes.isEmpty) {
        throw ArgumentError('defs[$i] is custom shape without any SubBox16 entries.');
      }
      palette
        ..[i * 4] = d.r
        ..[i * 4 + 1] = d.g
        ..[i * 4 + 2] = d.b
        ..[i * 4 + 3] = d.a;
      srgb24[i] = i == air || d.a <= 0
          ? 0
          : ((_toByte(d.a) << 24) |
                (_linearToSrgbByte(d.r) << 16) |
                (_linearToSrgbByte(d.g) << 8) |
                _linearToSrgbByte(d.b));
    }
  }

  /// Empty air cell ID.
  static const int air = 0;

  /// Maximum number of block definitions (`0..254`; ID `255` is reserved for scratch border sentinels).
  static const int maxDefinitions = 255;

  final List<VoxelBlockDef> _defs;
  final List<VoxelRenderShape> _renderShapes;
  final List<List<CollisionBox>> _boxes;

  /// Four linear floats (`r, g, b, a`) per block ID.
  final Float32List palette;

  /// Packed `0xAARRGGBB` sRGB color per block ID (`0` for air / invisible).
  final Uint32List srgb24;

  /// [VoxelShapeKind.index] per block ID.
  final Uint8List shapes;

  /// `1` where the ID occludes adjacent faces and light, else `0`.
  final Uint8List opaque;

  /// `1` where bodies collide with this block ID, else `0`.
  final Uint8List solid;

  /// Emitted light level (`0..15`) per block ID.
  final Uint8List emission;

  /// Liquid category index per block ID, or [VoxelBlockDef.noLiquid].
  final Int16List liquidKinds;

  /// Number of defined block IDs.
  int get count => _defs.length;

  /// Definition for [id].
  VoxelBlockDef def(int id) => _defs[id];

  /// [VoxelShapeKind] for [id].
  VoxelShapeKind shapeOf(int id) => _defs[id].shape;

  /// [VoxelRenderShape] for [id].
  VoxelRenderShape renderShapeOf(int id) => _renderShapes[id];

  /// Whether [id] blocks movement.
  bool isSolid(int id) => _defs[id].solid;

  /// Whether [id] occludes faces and attenuates light.
  bool isOpaque(int id) => _defs[id].opaque;

  /// Emitted light level (`0..15`) for [id].
  int emissionOf(int id) => _defs[id].emission;

  /// Static collision boxes for [id] in `0..1` space.
  List<CollisionBox> collisionBoxes(int id) => _boxes[id];

  /// Whether [id] is a liquid (source or flowing).
  bool isLiquid(int id) => _defs[id].liquidKind != VoxelBlockDef.noLiquid;

  /// Liquid kind for [id], or [VoxelBlockDef.noLiquid].
  int liquidKind(int id) => _defs[id].liquidKind;

  /// Whether [id] is a liquid source block.
  bool isLiquidSource(int id) => _defs[id].liquidSource;

  static int _toByte(double v) => (v.clamp(0.0, 1.0) * 255.0).round();

  static int _linearToSrgbByte(double linear) {
    final c = linear.clamp(0.0, 1.0);
    final srgb = c <= 0.0031308 ? 12.92 * c : 1.055 * math.pow(c, 1.0 / 2.4) - 0.055;
    return (srgb.clamp(0.0, 1.0) * 255.0).round();
  }
}
