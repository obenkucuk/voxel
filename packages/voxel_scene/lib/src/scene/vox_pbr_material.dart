import 'dart:math' as math;

import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/codec.dart';

/// Converts a single 8-bit sRGB channel (`0..255`) to linear RGB (`0.0..1.0`).
double srgbByteToLinear(int byte) {
  final c = (byte & 0xFF) / 255.0;
  return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

/// Extracts linear RGB `[0..1]` components from an `0xAARRGGBB` sRGB color.
Vector3 linearRgbFromSrgb(int srgbColor) =>
    Vector3(srgbByteToLinear(srgbColor >>> 16), srgbByteToLinear(srgbColor >>> 8), srgbByteToLinear(srgbColor));

/// Builds a `flutter_scene` [PhysicallyBasedMaterial] matching [mat] and
/// optional `0xAARRGGBB` palette [srgbColor].
///
/// When [applyBaseColor] is `true` and [srgbColor] is given, the converted
/// linear RGB channels populate `baseColorFactor`. Set [applyBaseColor] to
/// `false` for vertex-colored meshes that already carry sRGB-to-linear voxel
/// colors per vertex.
PhysicallyBasedMaterial buildPbrMaterialFromVox(
  VoxMaterial mat, {
  int? srgbColor,
  bool applyBaseColor = true,
  bool useTransmission = false,
}) {
  final paletteAlpha = srgbColor == null ? 1.0 : ((srgbColor >>> 24) & 0xFF) / 255.0;
  final combinedAlpha = (paletteAlpha * mat.opacity).clamp(0.0, 1.0);
  final Vector3? linearRgb = srgbColor == null ? null : linearRgbFromSrgb(srgbColor);
  final double r = applyBaseColor && linearRgb != null ? linearRgb.r : 1.0;
  final double g = applyBaseColor && linearRgb != null ? linearRgb.g : 1.0;
  final double b = applyBaseColor && linearRgb != null ? linearRgb.b : 1.0;

  final pbr = PhysicallyBasedMaterial()
    ..roughnessFactor = mat.roughness
    ..metallicFactor = mat.effectiveMetallic
    ..ior = mat.ior
    ..specular = mat.specular.clamp(0.0, 1.0);

  if (useTransmission && mat.transparency > 0.0) {
    pbr.transmission = mat.transparency;
    if ((applyBaseColor && linearRgb != null) || paletteAlpha < 1.0) {
      pbr.baseColorFactor = Vector4(r, g, b, paletteAlpha);
      if (paletteAlpha < 1.0) {
        pbr.alphaMode = AlphaMode.blend;
      }
    }
  } else if (mat.isTransparent || combinedAlpha < 1.0) {
    pbr
      ..baseColorFactor = Vector4(r, g, b, combinedAlpha)
      ..alphaMode = AlphaMode.blend;
  } else if (applyBaseColor && linearRgb != null) {
    pbr.baseColorFactor = Vector4(r, g, b, 1.0);
  }

  if (mat.isEmissive) {
    final rgb = linearRgb ?? Vector3(1.0, 1.0, 1.0);
    pbr
      ..emissiveFactor = Vector4(rgb.r, rgb.g, rgb.b, 1.0)
      ..emissiveStrength = mat.emit * mat.radiantFluxMultiplier;
  }

  return pbr;
}
