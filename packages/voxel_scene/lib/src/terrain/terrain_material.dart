import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as gpu;

/// Lit terrain surface material built on [PhysicallyBasedMaterial] with
/// `shaders/terrain.frag` for voxel lighting, per-cell `VoxelTint`, and
/// emission mixing while preserving Flutter Scene shadows, ambient, and fog.
class TerrainMaterial extends PhysicallyBasedMaterial {
  /// Creates a lit terrain material with the given [emissionMix] factor.
  TerrainMaterial({this.emissionMix = 0.5}) {
    final lib = _library;
    if (lib == null) return;
    _shader = lib['TerrainFragment']!;
    _cubeShader = lib['TerrainCubeFragment'];
    _shaderSlot = _shader!.getUniformSlot('TerrainInfo');
    _cubeShaderSlot = _cubeShader?.getUniformSlot('TerrainInfo');
    setFragmentShader(_shader!);
    setRadianceCubeFragmentShader(_cubeShader);
  }

  /// Asset key for the precompiled terrain shader bundle.
  static const String asset = 'packages/voxel_scene/assets/shaders/terrain.shaderbundle';
  static gpu.ShaderLibrary? _library;

  /// Whether [loadLibrary] has completed.
  static bool get loaded => _library != null;

  /// Resolves [name] from the loaded shader bundle.
  static gpu.Shader shader(String name) {
    final lib = _library;
    if (lib == null) {
      throw StateError('TerrainMaterial.loadLibrary has not finished; $name is in $asset');
    }
    return lib[name]!;
  }

  /// Loads `assets/shaders/terrain.shaderbundle` once per process.
  static Future<void> loadLibrary() async {
    if (_library != null) return;
    final lib = await gpu.loadShaderLibraryAsync(asset);
    for (final name in const ['TerrainFragment', 'TerrainCubeFragment', 'TerrainVertex', 'TerrainDepthVertex']) {
      if (lib == null || lib[name] == null) {
        throw Exception(
          '$asset does not contain compatible $name shaders; recompile with `fvm dart tool/build_shaders.dart`',
        );
      }
    }
    _library = lib;
  }

  /// Multiplier applied to sky-light illumination in the terrain fragment shader.
  double skyIntensity = 1.0;

  /// Blend factor controlling emissive voxel light contribution.
  double emissionMix;

  gpu.Shader? _shader;
  gpu.Shader? _cubeShader;
  gpu.UniformSlot? _shaderSlot;
  gpu.UniformSlot? _cubeShaderSlot;
  final Float32List _info = Float32List(4);

  @override
  void bind(gpu.RenderPass pass, TransientWriter transientsBuffer, Lighting lighting) {
    super.bind(pass, transientsBuffer, lighting);
    final shader = _shader;
    if (shader == null) return;
    final useCube = lighting.environmentMap.usesCubeRadianceLayout && _cubeShaderSlot != null;
    final slot = useCube ? _cubeShaderSlot! : _shaderSlot!;
    _info[0] = skyIntensity;
    _info[1] = emissionMix;
    pass.bindUniform(slot, transientsBuffer.emplace(ByteData.sublistView(_info)));
  }
}
