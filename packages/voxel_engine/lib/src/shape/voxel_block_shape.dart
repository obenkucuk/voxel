import '../core/voxel_model.dart';

const voxelFillerColor = 0xFF48505A;

/// A 10-unit cube with optional corner rounding and inset seam backing.
/// Rendering normalizes the cube to one unit (`pitch == 1`).
/// When enabled, backing closes seams between rounded corners; partial
/// edge/corner spans use only the convex hull of actual supporting corners,
/// never an unsupported box. Removed cube centers and large openings remain
/// empty. Radius uses the same units as [cubeSize].
class VoxelBlockShape {
  const VoxelBlockShape({
    this.cubeSize = 10,
    this.cubeCornerRadius = 0,
    this.seamBackingEnabled = true,
  }) : assert(cubeSize > 0 && cubeSize < double.infinity),
       assert(cubeCornerRadius >= 0 && cubeCornerRadius <= cubeSize / 2);

  final double cubeSize;
  final double cubeCornerRadius;
  final bool seamBackingEnabled;
  double get cornerRadius => cubeCornerRadius / cubeSize;

  /// Enabled backing closes visual seams of rounded facades.
  bool get hasBacking => seamBackingEnabled && cornerRadius > 0;

  /// One boundary contract joins full spans and partial supported hulls.
  /// Their exposed faces meet the rounded facade's flat core exactly. Core
  /// boxes remain inside the rounded cube; at maximal radius a thin core
  /// preserves valid backing geometry.
  double get backingInset => cornerRadius.clamp(0.0, .49);

  double get pitch => 1;

  double extent(int cells) => cells <= 0 ? 0 : cells.toDouble();
  double center(int cell) => cell + 0.5;
  int cellAt(double position) => position.floor();

  // Even subcells are cube spans; odd subcells are zero-width seam planes
  // that expand inward by [backingInset] when seam backing is active.
  double boundary(int subcell) => ((subcell + 1) >> 1).toDouble();
  int subcellAt(double position) => position.floor() * 2;

  /// Inward L∞ offset of the closed cube union. Core spans shrink and
  /// seam spans grow into their supporting cubes; occupancy remains the same
  /// all-touching-cell predicate below. Shrinking separate boxes would leak.
  double backingBoundary(int subcell) => boundary(subcell) + (subcell.isEven ? backingInset : -backingInset);

  int backingSubcellAt(double position) {
    final cell = (position - backingInset).floor();
    return cell * 2 + (position - cell >= 1 - backingInset ? 1 : 0);
  }

  /// Seam junctions exist only when all touching source cells are solid;
  /// intentional air in the model cannot be filled by an extrapolated seam.
  int colorAtSubcell(VoxelModel model, int x, int y, int z) {
    final bx = x >> 1, by = y >> 1, bz = z >> 1;
    final color = model.colorAt(bx, by, bz);
    if (color == 0) return 0;
    if (((x | y | z) & 1) == 0) return color;
    for (var dy = 0; dy <= (y & 1); dy++) {
      for (var dz = 0; dz <= (z & 1); dz++) {
        for (var dx = 0; dx <= (x & 1); dx++) {
          if (model.colorAt(bx + dx, by + dy, bz + dz) == 0) return 0;
        }
      }
    }
    return voxelFillerColor;
  }

  @override
  bool operator ==(Object other) =>
      other is VoxelBlockShape &&
      cubeSize == other.cubeSize &&
      cubeCornerRadius == other.cubeCornerRadius &&
      seamBackingEnabled == other.seamBackingEnabled;

  @override
  int get hashCode => Object.hash(cubeSize, cubeCornerRadius, seamBackingEnabled);
}
