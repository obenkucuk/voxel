import 'package:flutter_scene/scene.dart';
import 'package:voxel_engine/codec.dart';

import '../scene/vox_pbr_material.dart';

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

  /// Builds a [PhysicallyBasedMaterial] from a MagicaVoxel [VoxMaterial]
  /// descriptor and optional `0xAARRGGBB` [srgbColor] palette entry.
  ///
  /// When [applyBaseColor] is `true` and [srgbColor] is given, the converted
  /// linear RGB channels populate `baseColorFactor`. When [useTransmission] is
  /// `true`, transparent materials populate `transmission` instead of alpha
  /// blending unless [srgbColor] itself carries partial alpha.
  static PhysicallyBasedMaterial fromVoxMaterial(
    VoxMaterial mat, {
    int? srgbColor,
    bool applyBaseColor = true,
    bool useTransmission = false,
  }) => buildPbrMaterialFromVox(
    mat,
    srgbColor: srgbColor,
    applyBaseColor: applyBaseColor,
    useTransmission: useTransmission,
  );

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
