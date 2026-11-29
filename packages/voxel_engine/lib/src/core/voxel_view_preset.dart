/// Authored camera framing, independent of rendering and game settings.
final class VoxelViewPreset {
  const VoxelViewPreset({
    this.verticalSpan = 24,
    this.azimuth = -0.55,
    this.elevation = 1.1344640137963142,
    this.targetOffset = (x: 0, y: 0, z: 0),
    this.rotation,
    this.fitToViewport = true,
    this.automaticRotationAxis = (x: 0, y: 1, z: 0),
    this.rotationPivotOffset,
    this.shooterDepthOffset,
  }) : assert(verticalSpan > 0 && verticalSpan < double.infinity),
       assert(
         shooterDepthOffset == null || (shooterDepthOffset > -double.infinity && shooterDepthOffset < double.infinity),
       ),
       assert(azimuth > -double.infinity && azimuth < double.infinity),
       assert(elevation > -double.infinity && elevation < double.infinity);

  /// World units visible vertically across the complete scene viewport.
  final double verticalSpan;
  final double azimuth, elevation;
  final ({double x, double y, double z}) targetOffset;

  /// Full camera orientation, including roll, when authored independently of
  /// the usual yaw/elevation orbit. Resolved at the scene boundary.
  final ({double x, double y, double z, double w})? rotation;

  /// False preserves an authored orthographic scale and screen offset.
  final bool fitToViewport;

  /// Signed axis in the initial board frame, equivalent to the authored
  /// object's idle rotation. The controller resolves it into camera space
  /// once so manual rotations cannot reverse its on-screen direction.
  final ({double x, double y, double z}) automaticRotationAxis;

  /// Rotation center relative to the initial camera target.
  final ({double x, double y, double z})? rotationPivotOffset;

  /// Signed camera-forward distance from the board rotation pivot to the
  /// deployed shooter's root plane, in board units. Captured independently of
  /// targets and muzzle animation. Like verticalSpan and targetOffset, this
  /// remains in scene units when the rendered cube pitch changes; conversion
  /// into cell-center coordinates happens at the scene boundary.
  /// Null uses the camera target plane.
  final double? shooterDepthOffset;

  @override
  bool operator ==(Object other) =>
      other is VoxelViewPreset &&
      verticalSpan == other.verticalSpan &&
      azimuth == other.azimuth &&
      elevation == other.elevation &&
      targetOffset == other.targetOffset &&
      rotation == other.rotation &&
      fitToViewport == other.fitToViewport &&
      automaticRotationAxis == other.automaticRotationAxis &&
      rotationPivotOffset == other.rotationPivotOffset &&
      shooterDepthOffset == other.shooterDepthOffset;

  @override
  int get hashCode => Object.hash(
    verticalSpan,
    azimuth,
    elevation,
    targetOffset,
    rotation,
    fitToViewport,
    automaticRotationAxis,
    rotationPivotOffset,
    shooterDepthOffset,
  );
}
