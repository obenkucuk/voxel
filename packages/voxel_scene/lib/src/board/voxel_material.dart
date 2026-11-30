import 'package:flutter_scene/scene.dart';

/// Material helpers for board voxel rendering.
///
/// Custom `.fmat` materials ([PreprocessedMaterial]) can expose a
/// `rounded_surface` float uniform parameter toggled by
/// `VoxelRenderer.setRoundingShading`. Apps without a custom `.fmat` shader can
/// use [VoxelMaterial.standard] to obtain a ready-to-use PBR material.
abstract final class VoxelMaterial {
  /// Parameter name used by custom `.fmat` voxel shaders to toggle rounded
  /// surface normal shading.
  static const String roundedSurfaceParameter = 'rounded_surface';

  /// Creates a standard PBR material suitable for board voxel rendering when no
  /// custom `.fmat` shader is supplied.
  static PhysicallyBasedMaterial standard({double roughness = 0.5, double metallic = 0.0, double specular = 0.5}) =>
      PhysicallyBasedMaterial()
        ..roughnessFactor = roughness
        ..metallicFactor = metallic
        ..specular = specular;

  /// Whether [material] supports toggling rounded-surface normal shading via
  /// [setRoundingShading].
  static bool isRoundingShadingSupported(Material material) => material is PreprocessedMaterial;

  /// Updates the `rounded_surface` parameter on [material] when supported.
  static void setRoundingShading(Material material, bool enabled) {
    if (material is PreprocessedMaterial) {
      material.parameters.setFloat(roundedSurfaceParameter, enabled ? 1.0 : 0.0);
    }
  }
}
