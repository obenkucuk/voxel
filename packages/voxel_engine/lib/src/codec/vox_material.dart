import 'dart:math' as math;
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../core/voxel_view_preset.dart';

/// An application-specific or passthrough 4-character ASCII `.vox` chunk.
typedef VoxCustomChunk = ({String id, Uint8List content});

/// MagicaVoxel `MATL` surface material model types.
enum VoxMaterialType {
  /// Standard matte Lambertian surface (`_diffuse`).
  diffuse,

  /// Conductor / metallic surface (`_metal`).
  metal,

  /// Dielectric refractive / transparent surface (`_glass`).
  glass,

  /// Self-illuminated emissive surface (`_emit`).
  emit,

  /// Blended PBR material supporting metallic, glass, and emission (`_blend`).
  blend,

  /// Volumetric / participating media (`_media` / `_cloud`).
  media,
}

const MapEquality<String, String> _attrEq = MapEquality<String, String>();
final RegExp _wsRe = RegExp(r'\s+');

/// Parsed MagicaVoxel `MATL` chunk describing PBR surface properties for a
/// palette slot (`0..255`).
@immutable
final class VoxMaterial {
  /// Creates a MagicaVoxel material descriptor for palette slot [id].
  const VoxMaterial({
    required this.id,
    this.type = VoxMaterialType.diffuse,
    this.weight = 1.0,
    this.roughness = 0.9,
    this.metallic = 0.0,
    this.specular = 0.5,
    this.ior = 1.3,
    this.transparency = 0.0,
    this.emit = 0.0,
    this.flux = 0.0,
    this.ldr = 0.0,
    this.attributes = const {},
  });

  /// Synthesizes the default matte diffuse material for palette slot [id].
  const VoxMaterial.diffuse([this.id = 0])
    : type = VoxMaterialType.diffuse,
      weight = 1.0,
      roughness = 0.9,
      metallic = 0.0,
      specular = 0.5,
      ior = 1.3,
      transparency = 0.0,
      emit = 0.0,
      flux = 0.0,
      ldr = 0.0,
      attributes = const {};

  /// Parses a `MATL` chunk dictionary [attrs] for palette slot [id].
  factory VoxMaterial.fromAttributes(int id, Map<String, String> attrs) {
    final type = switch (attrs['_type']) {
      '_metal' => VoxMaterialType.metal,
      '_glass' => VoxMaterialType.glass,
      '_emit' => VoxMaterialType.emit,
      '_blend' => VoxMaterialType.blend,
      '_media' || '_cloud' => VoxMaterialType.media,
      _ => VoxMaterialType.diffuse,
    };
    final weight = (double.tryParse(attrs['_weight'] ?? '') ?? 1.0).clamp(0.0, 1.0);
    final roughness = (double.tryParse(attrs['_rough'] ?? '') ?? (type == VoxMaterialType.diffuse ? 0.9 : 0.1)).clamp(
      0.0,
      1.0,
    );
    final metallic = switch (type) {
      VoxMaterialType.blend => (double.tryParse(attrs['_metal'] ?? '') ?? 0.0).clamp(0.0, 1.0),
      VoxMaterialType.metal => weight,
      _ => 0.0,
    };
    final specular = (double.tryParse(attrs['_sp'] ?? '') ?? 0.5).clamp(0.0, 2.0);
    final ri = double.tryParse(attrs['_ri'] ?? '');
    final iorAttr = double.tryParse(attrs['_ior'] ?? '');
    double normalizeIor(double v) => math.max(1.0, v < 1.0 ? 1.0 + v : v);
    final double ior;
    if (ri != null) {
      ior = normalizeIor(ri);
    } else if (iorAttr != null) {
      ior = normalizeIor(iorAttr);
    } else {
      ior = 1.3;
    }

    final double transparency;
    if (type == VoxMaterialType.glass || type == VoxMaterialType.media || type == VoxMaterialType.blend) {
      final transAttr = double.tryParse(attrs['_trans'] ?? '') ?? double.tryParse(attrs['_alpha'] ?? '');
      final rawTrans = transAttr ?? (type == VoxMaterialType.glass ? 0.5 : 0.0);
      transparency = (rawTrans * weight).clamp(0.0, 1.0);
    } else {
      transparency = 0.0;
    }

    final double emit;
    if (type == VoxMaterialType.emit || type == VoxMaterialType.blend) {
      final rawEmit = double.tryParse(attrs['_emit'] ?? '') ?? (type == VoxMaterialType.emit ? 1.0 : 0.0);
      emit = (rawEmit * weight).clamp(0.0, 1.0);
    } else {
      emit = 0.0;
    }

    final flux = (double.tryParse(attrs['_flux'] ?? '') ?? 0.0).clamp(0.0, 4.0);
    final ldr = (double.tryParse(attrs['_ldr'] ?? '') ?? 0.0).clamp(0.0, 1.0);

    return VoxMaterial(
      id: id,
      type: type,
      weight: weight,
      roughness: roughness,
      metallic: metallic,
      specular: specular,
      ior: ior,
      transparency: transparency,
      emit: emit,
      flux: flux,
      ldr: ldr,
      attributes: Map<String, String>.unmodifiable(attrs),
    );
  }

  /// Palette slot index (`0..255`).
  final int id;

  /// MagicaVoxel shader material type.
  final VoxMaterialType type;

  /// Material blend weight (`0.0..1.0`).
  final double weight;

  /// Surface roughness (`0.0..1.0`).
  final double roughness;

  /// Explicit `_metal` factor (`0.0..1.0`) for `blend` or `weight` for `metal`.
  final double metallic;

  /// Specular intensity (`0.0..2.0`, `_sp`).
  final double specular;

  /// Index of refraction (`>= 1.0`).
  final double ior;

  /// Effective transparency (`0.0` = opaque, `1.0` = fully transparent).
  final double transparency;

  /// Effective emission weight (`0.0..1.0`).
  final double emit;

  /// Power-of-10 radiant flux exponent (`0.0..4.0`, `_flux`).
  final double flux;

  /// Low-dynamic-range blend factor (`0.0..1.0`, `_ldr`).
  final double ldr;

  /// Unmodifiable raw `MATL` attribute dictionary (empty for synthesized defaults).
  final Map<String, String> attributes;

  /// Whether this is an unmodified default diffuse material.
  bool get isDefaultDiffuse =>
      type == VoxMaterialType.diffuse &&
      attributes.isEmpty &&
      roughness == 0.9 &&
      metallic == 0.0 &&
      transparency == 0.0 &&
      emit == 0.0;

  /// Effective metallic factor in `0.0..1.0` for PBR shaders.
  double get effectiveMetallic => switch (type) {
    VoxMaterialType.metal => weight.clamp(0.0, 1.0),
    VoxMaterialType.blend => (metallic * weight).clamp(0.0, 1.0),
    _ => 0.0,
  };

  /// Surface opacity (`1.0 - transparency`, clamped to `0.0..1.0`).
  double get opacity => (1.0 - transparency).clamp(0.0, 1.0);

  /// Whether this material transmits light / renders transparently.
  bool get isTransparent =>
      (type == VoxMaterialType.glass || type == VoxMaterialType.media || type == VoxMaterialType.blend) &&
      transparency > 0.0;

  /// Whether this material emits light.
  bool get isEmissive => (type == VoxMaterialType.emit || type == VoxMaterialType.blend) && emit > 0.0;

  /// Linear radiant multiplier `10^flux` for emissive materials, or `0.0`.
  double get radiantFluxMultiplier => isEmissive ? math.pow(10.0, flux.clamp(0.0, 4.0)).toDouble() : 0.0;

  /// Quantized `0..15` block light emission level for `VoxelBlockTable`.
  int get lightEmission15 =>
      !isEmissive ? 0 : ((emit * (1.0 + flux.clamp(0.0, 4.0) * 0.25)).clamp(0.0, 1.0) * 15.0).round().clamp(1, 15);

  /// Returns [attributes] when present, or synthesizes canonical `MATL` dict keys.
  Map<String, String> toAttributes() {
    if (attributes.isNotEmpty) return attributes;
    final typeStr = switch (type) {
      VoxMaterialType.diffuse => '_diffuse',
      VoxMaterialType.metal => '_metal',
      VoxMaterialType.glass => '_glass',
      VoxMaterialType.emit => '_emit',
      VoxMaterialType.blend => '_blend',
      VoxMaterialType.media => '_media',
    };
    return <String, String>{
      '_type': typeStr,
      '_weight': '$weight',
      '_rough': '$roughness',
      '_sp': '$specular',
      '_ior': '${ior - 1.0}',
      '_ri': '$ior',
      if (type == VoxMaterialType.blend || metallic > 0.0) '_metal': '$metallic',
      if (isTransparent || transparency > 0.0)
        '_trans': '${weight > 0.0 ? (transparency / weight).clamp(0.0, 1.0) : transparency}',
      if (isEmissive || emit > 0.0) '_emit': '${weight > 0.0 ? (emit / weight).clamp(0.0, 1.0) : emit}',
      if (flux > 0.0) '_flux': '$flux',
      if (ldr > 0.0) '_ldr': '$ldr',
    };
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is VoxMaterial &&
          id == other.id &&
          type == other.type &&
          weight == other.weight &&
          roughness == other.roughness &&
          metallic == other.metallic &&
          specular == other.specular &&
          ior == other.ior &&
          transparency == other.transparency &&
          emit == other.emit &&
          flux == other.flux &&
          ldr == other.ldr &&
          _attrEq.equals(attributes, other.attributes));

  @override
  int get hashCode => Object.hash(
    id,
    type,
    weight,
    roughness,
    metallic,
    specular,
    ior,
    transparency,
    emit,
    flux,
    ldr,
    _attrEq.hash(attributes),
  );
}

/// Parsed MagicaVoxel `LAYR` chunk metadata.
@immutable
final class VoxLayer {
  /// Creates a MagicaVoxel layer descriptor with [id].
  const VoxLayer({required this.id, this.name, this.hidden = false, this.color, this.attributes = const {}});

  /// Parses a `LAYR` chunk dictionary [attrs] for layer [id].
  factory VoxLayer.fromAttributes(int id, Map<String, String> attrs) {
    final name = attrs['_name'];
    final hidden = attrs['_hidden'] == '1';
    int? color;
    final colorRaw = attrs['_color'];
    if (colorRaw != null) {
      final parts = colorRaw.trim().split(_wsRe);
      if (parts.length == 3) {
        final r = int.tryParse(parts[0]);
        final g = int.tryParse(parts[1]);
        final b = int.tryParse(parts[2]);
        if (r != null && g != null && b != null && r >= 0 && r <= 255 && g >= 0 && g <= 255 && b >= 0 && b <= 255) {
          color = 0xFF000000 | (r << 16) | (g << 8) | b;
        }
      }
    }
    return VoxLayer(
      id: id,
      name: name,
      hidden: hidden,
      color: color,
      attributes: Map<String, String>.unmodifiable(attrs),
    );
  }

  /// Numeric layer identifier.
  final int id;

  /// Optional display name (`_name`).
  final String? name;

  /// Whether nodes on this layer are hidden (`_hidden == '1'`).
  final bool hidden;

  /// Optional packed `0xFFRRGGBB` UI layer color (`_color`).
  final int? color;

  /// Unmodifiable raw `LAYR` attribute dictionary.
  final Map<String, String> attributes;

  /// Returns [attributes] when present, or synthesizes `LAYR` dict keys.
  Map<String, String> toAttributes() {
    if (attributes.isNotEmpty) return attributes;
    return <String, String>{
      '_name': ?name,
      if (hidden) '_hidden': '1',
      if (color != null) '_color': '${(color! >> 16) & 0xFF} ${(color! >> 8) & 0xFF} ${color! & 0xFF}',
    };
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is VoxLayer &&
          id == other.id &&
          name == other.name &&
          hidden == other.hidden &&
          color == other.color &&
          _attrEq.equals(attributes, other.attributes));

  @override
  int get hashCode => Object.hash(id, name, hidden, color, _attrEq.hash(attributes));
}

/// Parsed MagicaVoxel `rCAM` camera chunk.
@immutable
final class VoxCamera {
  /// Creates a MagicaVoxel camera descriptor.
  const VoxCamera({
    required this.id,
    this.mode = 'pers',
    this.focus = (x: 0.0, y: 0.0, z: 0.0),
    this.angleDegrees = (pitch: 0.0, yaw: 0.0, roll: 0.0),
    this.radius = 100.0,
    this.frustum,
    this.fov = 45.0,
    this.attributes = const {},
  });

  /// Parses an `rCAM` chunk dictionary [attrs] for camera [id].
  factory VoxCamera.fromAttributes(int id, Map<String, String> attrs) {
    final mode = attrs['_mode'] ?? 'pers';
    var focus = (x: 0.0, y: 0.0, z: 0.0);
    final focusRaw = attrs['_focus'];
    if (focusRaw != null) {
      final parts = focusRaw.trim().split(_wsRe);
      if (parts.length == 3) {
        final fx = double.tryParse(parts[0]);
        final fy = double.tryParse(parts[1]);
        final fz = double.tryParse(parts[2]);
        if (fx != null && fy != null && fz != null) {
          focus = (x: fx, y: fy, z: fz);
        }
      }
    }
    var angleDegrees = (pitch: 0.0, yaw: 0.0, roll: 0.0);
    final angleRaw = attrs['_angle'];
    if (angleRaw != null) {
      final parts = angleRaw.trim().split(_wsRe);
      if (parts.length == 3) {
        final p = double.tryParse(parts[0]);
        final y = double.tryParse(parts[1]);
        final r = double.tryParse(parts[2]);
        if (p != null && y != null && r != null) {
          angleDegrees = (pitch: p, yaw: y, roll: r);
        }
      }
    }
    final radius = double.tryParse(attrs['_radius'] ?? '') ?? 100.0;
    final frustum = double.tryParse(attrs['_frustum'] ?? '');
    final fov = double.tryParse(attrs['_fov'] ?? '') ?? 45.0;
    return VoxCamera(
      id: id,
      mode: mode,
      focus: focus,
      angleDegrees: angleDegrees,
      radius: radius,
      frustum: frustum,
      fov: fov,
      attributes: Map<String, String>.unmodifiable(attrs),
    );
  }

  /// Camera slot identifier.
  final int id;

  /// Projection mode (`'pers'`, `'orth'`, `'iso'`, `'free'`, `'pano'`).
  final String mode;

  /// Camera focus target in MagicaVoxel Z-up coordinates.
  final ({double x, double y, double z}) focus;

  /// Euler camera angles `(pitch, yaw, roll)` in degrees.
  final ({double pitch, double yaw, double roll}) angleDegrees;

  /// Orbit distance from [focus].
  final double radius;

  /// Optional orthographic frustum scale (`_frustum`).
  final double? frustum;

  /// Vertical field of view in degrees (`_fov`).
  final double fov;

  /// Unmodifiable raw `rCAM` attribute dictionary.
  final Map<String, String> attributes;

  /// Returns [attributes] when present, or synthesizes canonical `rCAM` dict keys.
  Map<String, String> toAttributes() {
    if (attributes.isNotEmpty) return attributes;
    return <String, String>{
      '_mode': mode,
      '_focus': '${focus.x} ${focus.y} ${focus.z}',
      '_angle': '${angleDegrees.pitch} ${angleDegrees.yaw} ${angleDegrees.roll}',
      '_radius': '$radius',
      if (frustum != null) '_frustum': '$frustum',
      '_fov': '$fov',
    };
  }

  /// Converts this MagicaVoxel camera into an engine [VoxelViewPreset] relative
  /// to Y-up [sceneCenter].
  VoxelViewPreset toViewPreset({({double x, double y, double z}) sceneCenter = (x: 0.0, y: 0.0, z: 0.0)}) {
    final targetOffset = (x: focus.x - sceneCenter.x, y: focus.z - sceneCenter.y, z: -focus.y - sceneCenter.z);
    final elevation = angleDegrees.pitch * (math.pi / 180.0);
    final azimuth = angleDegrees.yaw * (math.pi / 180.0);
    final double verticalSpan;
    if ((mode == 'orth' || mode == 'iso') && frustum != null && frustum! > 0) {
      verticalSpan = math.max(1e-3, radius.abs() > 0 ? 2.0 * radius.abs() * frustum! : 2.0 * frustum!);
    } else {
      final fovRad = fov.clamp(1.0, 179.0) * (math.pi / 180.0);
      verticalSpan = radius.abs() > 0 ? math.max(1e-3, 2.0 * radius.abs() * math.tan(fovRad * 0.5)) : 24.0;
    }
    return VoxelViewPreset(
      verticalSpan: verticalSpan,
      azimuth: azimuth,
      elevation: elevation,
      targetOffset: targetOffset,
      fitToViewport: mode != 'orth' && mode != 'iso',
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is VoxCamera &&
          id == other.id &&
          mode == other.mode &&
          focus == other.focus &&
          angleDegrees == other.angleDegrees &&
          radius == other.radius &&
          frustum == other.frustum &&
          fov == other.fov &&
          _attrEq.equals(attributes, other.attributes));

  @override
  int get hashCode => Object.hash(id, mode, focus, angleDegrees, radius, frustum, fov, _attrEq.hash(attributes));
}
