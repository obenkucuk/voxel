import 'package:vector_math/vector_math.dart' as vm;

import '../core/voxel_render_shape.dart';
import 'voxel_analytical_shape.dart';

/// Data-oriented canonical voxel shape primitives shared across all game genres
/// (board/puzzle games and open-world terrain/sandbox games).
///
/// Games define block and object geometries solely through these 4 primitives
/// so meshing, BVH broad-phase, collision, and analytical raycasting execute
/// over flat typed data with zero virtual dispatch in hot loops.
sealed class VoxelShapePrimitive {
  const VoxelShapePrimitive();

  /// Full unit `1×1×1` cube (fastest greedy-mesh & 1-bit occupancy path).
  static const FullCubePrimitive fullCube = FullCubePrimitive();

  /// Builds the exact analytical ray/projection surface at [origin] scaled by
  /// [pitch], or `null` for non-solid thin visual quads.
  VoxelAnalyticalShape? toAnalyticalShape(vm.Vector3 origin, {double pitch = 1.0});
}

/// Full `1×1×1` axis-aligned unit cube.
final class FullCubePrimitive extends VoxelShapePrimitive {
  const FullCubePrimitive();

  @override
  VoxelAnalyticalShape toAnalyticalShape(vm.Vector3 origin, {double pitch = 1.0}) =>
      VoxelAnalyticalShape.box(vm.Aabb3.minMax(origin.clone(), origin + vm.Vector3.all(pitch)));
}

/// Rounded cuboid with normalized bevel radius in `[0, 0.5]`.
final class RoundedBoxPrimitive extends VoxelShapePrimitive {
  const RoundedBoxPrimitive(this.cornerRadius, {this.sizeX = 1, this.sizeY = 1, this.sizeZ = 1})
    : assert(cornerRadius >= 0 && cornerRadius <= 0.5),
      assert(sizeX > 0 && sizeY > 0 && sizeZ > 0);

  final double cornerRadius;
  final int sizeX, sizeY, sizeZ;

  @override
  VoxelAnalyticalShape toAnalyticalShape(vm.Vector3 origin, {double pitch = 1.0}) {
    final box = vm.Aabb3.minMax(
      origin.clone(),
      vm.Vector3(origin.x + sizeX * pitch, origin.y + sizeY * pitch, origin.z + sizeZ * pitch),
    );
    return cornerRadius <= 0
        ? VoxelAnalyticalShape.box(box)
        : VoxelAnalyticalShape.roundedBox(box, cornerRadius * pitch);
  }
}

/// Compound union of axis-aligned sub-boxes in `1/16` cell units (`SubBox16`)
/// or multi-cell game shapes (stairs, fences, slabs, keys, gates, snakes).
final class CompoundBoxesPrimitive extends VoxelShapePrimitive {
  const CompoundBoxesPrimitive(this.boxes);

  final List<SubBox16> boxes;

  @override
  VoxelAnalyticalShape? toAnalyticalShape(vm.Vector3 origin, {double pitch = 1.0}) {
    if (boxes.isEmpty) return null;
    final ox = origin.x, oy = origin.y, oz = origin.z;
    if (boxes.length == 1) {
      final b = boxes.first;
      return VoxelAnalyticalShape.box(
        vm.Aabb3.minMax(
          vm.Vector3(ox + b.x0 * pitch, oy + b.y0 * pitch, oz + b.z0 * pitch),
          vm.Vector3(ox + b.x1 * pitch, oy + b.y1 * pitch, oz + b.z1 * pitch),
        ),
      );
    }
    return VoxelAnalyticalShape.boxes([
      for (final b in boxes)
        vm.Aabb3.minMax(
          vm.Vector3(ox + b.x0 * pitch, oy + b.y0 * pitch, oz + b.z0 * pitch),
          vm.Vector3(ox + b.x1 * pitch, oy + b.y1 * pitch, oz + b.z1 * pitch),
        ),
    ]);
  }
}

/// Thin/non-solid visual geometry (crossed foliage, flat floor rails/wires,
/// thin wall panels).
enum ThinQuadLayout { cross, floor, panelX, panelZ }

final class ThinQuadPrimitive extends VoxelShapePrimitive {
  const ThinQuadPrimitive(this.layout);

  final ThinQuadLayout layout;

  @override
  VoxelAnalyticalShape? toAnalyticalShape(vm.Vector3 origin, {double pitch = 1.0}) => null;
}

/// Maps [VoxelRenderShape] onto the canonical 4-primitive shape system.
extension VoxelRenderShapePrimitive on VoxelRenderShape {
  VoxelShapePrimitive toPrimitive({double cornerRadius = 0}) {
    return switch (kind) {
      VoxelShapeKind.cube => cornerRadius > 0 ? RoundedBoxPrimitive(cornerRadius) : VoxelShapePrimitive.fullCube,
      VoxelShapeKind.liquid => VoxelShapePrimitive.fullCube,
      VoxelShapeKind.slab => const CompoundBoxesPrimitive([SubBox16(0, 0, 0, 16, 8, 16)]),
      VoxelShapeKind.fence => const CompoundBoxesPrimitive([SubBox16(6, 0, 6, 10, 16, 10)]),
      VoxelShapeKind.stairsN => const CompoundBoxesPrimitive([
        SubBox16(0, 0, 0, 16, 8, 16),
        SubBox16(0, 8, 0, 16, 16, 8),
      ]),
      VoxelShapeKind.stairsS => const CompoundBoxesPrimitive([
        SubBox16(0, 0, 0, 16, 8, 16),
        SubBox16(0, 8, 8, 16, 16, 16),
      ]),
      VoxelShapeKind.stairsE => const CompoundBoxesPrimitive([
        SubBox16(0, 0, 0, 16, 8, 16),
        SubBox16(8, 8, 0, 16, 16, 16),
      ]),
      VoxelShapeKind.stairsW => const CompoundBoxesPrimitive([
        SubBox16(0, 0, 0, 16, 8, 16),
        SubBox16(0, 8, 0, 8, 16, 16),
      ]),
      VoxelShapeKind.torch || VoxelShapeKind.wallTorch => const CompoundBoxesPrimitive([SubBox16(7, 0, 7, 9, 10, 9)]),
      VoxelShapeKind.custom => CompoundBoxesPrimitive(subBoxes),
      VoxelShapeKind.cross || VoxelShapeKind.flower => const ThinQuadPrimitive(ThinQuadLayout.cross),
      VoxelShapeKind.panelX => const ThinQuadPrimitive(ThinQuadLayout.panelX),
      VoxelShapeKind.panelZ || VoxelShapeKind.ladder => const ThinQuadPrimitive(ThinQuadLayout.panelZ),
      VoxelShapeKind.wire ||
      VoxelShapeKind.railNs ||
      VoxelShapeKind.railEw ||
      VoxelShapeKind.railNe ||
      VoxelShapeKind.railNw ||
      VoxelShapeKind.railSe ||
      VoxelShapeKind.railSw ||
      VoxelShapeKind.railSlopeN ||
      VoxelShapeKind.railSlopeE ||
      VoxelShapeKind.railSlopeS ||
      VoxelShapeKind.railSlopeW => const ThinQuadPrimitive(ThinQuadLayout.floor),
    };
  }
}
