/// A 10-unit cube with optional corner rounding.
/// Rendering normalizes the cube to one unit (`pitch == 1`).
/// Radius uses the same units as [cubeSize].
class VoxelBlockShape {
  /// Creates a block shape with [cubeSize] and optional [cubeCornerRadius].
  const VoxelBlockShape({this.cubeSize = 10, this.cubeCornerRadius = 0})
    : assert(cubeSize > 0 && cubeSize < double.infinity),
      assert(cubeCornerRadius >= 0 && cubeCornerRadius <= cubeSize / 2);

  /// Reference cube size in design units.
  final double cubeSize;

  /// Corner rounding radius in the same units as [cubeSize].
  final double cubeCornerRadius;

  /// Normalized corner rounding radius in `[0, 0.5]`.
  double get cornerRadius => cubeCornerRadius / cubeSize;

  /// Normalized cell pitch (`1.0`).
  double get pitch => 1;

  /// Returns the normalized span of [cells] consecutive cells.
  double extent(int cells) => cells <= 0 ? 0 : cells.toDouble();

  /// Returns the normalized center coordinate of [cell].
  double center(int cell) => cell + 0.5;

  /// Returns the integer cell index containing [position].
  int cellAt(double position) => position.floor();

  // Even subcells are cube spans; odd subcells are zero-width seam planes.
  /// Returns the normalized boundary coordinate for [subcell].
  double boundary(int subcell) => ((subcell + 1) >> 1).toDouble();

  /// Returns the even subcell index containing [position].
  int subcellAt(double position) => position.floor() * 2;

  @override
  bool operator ==(Object other) =>
      other is VoxelBlockShape && cubeSize == other.cubeSize && cubeCornerRadius == other.cubeCornerRadius;

  @override
  int get hashCode => Object.hash(cubeSize, cubeCornerRadius);
}
