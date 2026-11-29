/// A 10-unit cube with optional corner rounding.
/// Rendering normalizes the cube to one unit (`pitch == 1`).
/// Radius uses the same units as [cubeSize].
class VoxelBlockShape {
  const VoxelBlockShape({
    this.cubeSize = 10,
    this.cubeCornerRadius = 0,
  }) : assert(cubeSize > 0 && cubeSize < double.infinity),
       assert(cubeCornerRadius >= 0 && cubeCornerRadius <= cubeSize / 2);

  final double cubeSize;
  final double cubeCornerRadius;
  double get cornerRadius => cubeCornerRadius / cubeSize;

  double get pitch => 1;

  double extent(int cells) => cells <= 0 ? 0 : cells.toDouble();
  double center(int cell) => cell + 0.5;
  int cellAt(double position) => position.floor();

  // Even subcells are cube spans; odd subcells are zero-width seam planes.
  double boundary(int subcell) => ((subcell + 1) >> 1).toDouble();
  int subcellAt(double position) => position.floor() * 2;

  @override
  bool operator ==(Object other) =>
      other is VoxelBlockShape &&
      cubeSize == other.cubeSize &&
      cubeCornerRadius == other.cubeCornerRadius;

  @override
  int get hashCode => Object.hash(cubeSize, cubeCornerRadius);
}
