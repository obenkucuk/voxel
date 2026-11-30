import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as scene_gpu;
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';

import '../scene/voxel_gpu_buffers.dart';
import 'terrain_material.dart';

typedef _TerrainShaderSlots = ({scene_gpu.UniformSlot frameInfo, scene_gpu.UniformSlot transform});

/// GPU-instanced `12`-byte (`uvec3`) terrain geometry drawing all quads of a
/// region surface in one draw call using shared 4-corner unit quad templates.
class InstancedTerrainGeometry extends Geometry {
  /// Creates instanced terrain geometry from packed [quadWords] and local
  /// [bounds].
  factory InstancedTerrainGeometry(Uint32List quadWords, Aabb3 bounds, {required VoxelGpuBufferPool pool}) {
    final frameInfo = Float32List(20);
    final transform = Float32List(20);
    return InstancedTerrainGeometry._(
      quadWords,
      bounds,
      pool: pool,
      frameInfo: frameInfo,
      frameInfoBytes: ByteData.sublistView(frameInfo),
      transform: transform,
      transformBytes: ByteData.sublistView(transform),
    );
  }

  InstancedTerrainGeometry._(
    Uint32List quadWords,
    Aabb3 bounds, {
    required this.pool,
    required this._frameInfo,
    required this._frameInfoBytes,
    required this._transform,
    required this._transformBytes,
  }) : quadCount = quadWords.length ~/ 3 {
    setVertexShader(_vertexShader ??= TerrainMaterial.shader('TerrainVertex'));
    final templates = SharedVoxelTemplates.resolve();
    final recordBytes = quadWords.lengthInBytes;
    final lease = rawVoxelGpuBufferPool(pool).acquire(recordBytes > 0 ? recordBytes : 16);
    _lease = lease;
    if (recordBytes > 0) {
      scene_gpu.writeGeometryData(lease.buffer, quadWords, destinationOffsetInBytes: 0);
      lease.buffer.flush(offsetInBytes: 0, lengthInBytes: recordBytes);
    }
    final recordView = scene_gpu.BufferView(lease.buffer, offsetInBytes: 0, lengthInBytes: recordBytes);
    setVertexLayout(_terrainLayout, bindsModelTransform: false);
    // ignore: invalid_use_of_internal_member
    setVertexStreams([templates.quadCornerUint32, recordView], 4);
    setIndices(templates.quadIndices, scene_gpu.IndexType.int16);
    setLocalBounds(bounds, Sphere.centerRadius(bounds.center, (bounds.max - bounds.min).length * 0.5));
  }

  static scene_gpu.Shader? _vertexShader;
  static scene_gpu.Shader? _depthVertexShader;

  static final Expando<_TerrainShaderSlots> _uniformSlots = Expando<_TerrainShaderSlots>('terrainUniformSlots');

  static _TerrainShaderSlots _slotsFor(scene_gpu.Shader shader) => _uniformSlots[shader] ??= (
    frameInfo: shader.getUniformSlot('FrameInfo'),
    transform: shader.getUniformSlot('VoxelTransform'),
  );

  static const VertexBufferDescriptor _cornerBuffer = VertexBufferDescriptor(
    strideInBytes: 4,
    attributes: [VertexAttributeDescriptor(name: 'corner_code', format: scene_gpu.VertexFormat.uint32)],
  );

  static const VertexBufferDescriptor _recordBuffer = VertexBufferDescriptor(
    strideInBytes: 12,
    stepMode: scene_gpu.VertexStepMode.instance,
    attributes: [VertexAttributeDescriptor(name: 'quad_record', format: scene_gpu.VertexFormat.uint32x3)],
  );

  static const VertexLayoutDescriptor _terrainLayout = VertexLayoutDescriptor(buffers: [_cornerBuffer, _recordBuffer]);

  /// The number of terrain quad instances drawn by this geometry.
  final int quadCount;

  /// The quarantined GPU buffer pool from which instance storage is leased.
  final VoxelGpuBufferPool pool;
  PooledBufferLease<scene_gpu.DeviceBuffer>? _lease;

  final Float32List _frameInfo;
  final ByteData _frameInfoBytes;
  final Float32List _transform;
  final ByteData _transformBytes;

  @override
  VertexLayoutDescriptor? get defaultVertexLayout => _terrainLayout;

  @override
  ({scene_gpu.Shader shader, VertexLayoutDescriptor layout})? get depthOnlyVertex =>
      (shader: _depthVertexShader ??= TerrainMaterial.shader('TerrainDepthVertex'), layout: _terrainLayout);

  @override
  String get materialVertexVariant => 'terrain';

  @override
  void bind(
    scene_gpu.RenderPass pass,
    TransientWriter transientsBuffer,
    Matrix4 modelTransform,
    Matrix4 cameraTransform,
    Vector3 cameraPosition, {
    scene_gpu.Shader? shaderOverride,
    double depthBias = 0.0,
  }) {
    // ignore: invalid_use_of_internal_member
    bindGeometryBuffers(pass);
    _frameInfo
      ..setAll(0, cameraTransform.storage)
      ..[16] = cameraPosition.x
      ..[17] = cameraPosition.y
      ..[18] = cameraPosition.z
      ..[19] = depthBias;
    _transform.setAll(0, modelTransform.storage);
    final slots = _slotsFor(shaderOverride ?? vertexShader);
    pass.bindUniform(slots.frameInfo, transientsBuffer.emplace(_frameInfoBytes));
    pass.bindUniform(slots.transform, transientsBuffer.emplace(_transformBytes));
  }

  @override
  void draw(scene_gpu.RenderPass pass, {int instanceCount = 1}) => super.draw(pass, instanceCount: quadCount);

  /// Returns the leased device buffer to [VoxelGpuBufferPool] once this
  /// geometry is retired from a rebuilt or unloaded region.
  void releaseBuffer() {
    final lease = _lease;
    if (lease != null) {
      _lease = null;
      rawVoxelGpuBufferPool(pool).release(lease);
    }
  }
}
