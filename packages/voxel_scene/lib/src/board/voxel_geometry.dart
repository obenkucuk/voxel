import 'dart:typed_data';

import 'package:flutter_scene/gpu.dart' as gpu;
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as scene_gpu;
import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

import '../scene/voxel_gpu_buffers.dart';

/// Compact resident records expanded by a custom vertex stage. Standard PBR
/// shading, depth and shadows continue through Flutter Scene.
class VoxelGeometry {
  VoxelGeometry._(this._library);
  final gpu.ShaderLibrary _library;
  final VoxelGpuRecordStore _recordStore = VoxelGpuRecordStore();

  static Future<VoxelGeometry>? _shared;

  /// First 36 indices (12 triangles) of `RoundedBoxTemplate` form the 6 flat
  /// outer faces of each merged cuboid when `voxel.shape.x` (radius) is 0.
  static const int shadowProxyIndexCount = 36;

  /// Up to 0.30 pitch radius, `shadowNormalBias: 0.25` + `shadowDepthBias: 0.12`
  /// keep rounded bevels strictly outside the sharp proxy silhouette.
  static const double maxShadowProxyRadius = 0.30;

  static const MeshDrawSelection _shadowProxySelection = MeshDrawSelection(indexCount: shadowProxyIndexCount);

  /// Selects the 12-triangle (`indexCount: 36`) sharp cuboid silhouette in
  /// `ShadowPass` (`7.67x` fewer triangles than 276-index rounded boxes) while
  /// drawing full rounded bevels in color and depth passes.
  static MeshDrawSelection selectRoundedDraw(
    MeshDrawPass pass, {
    required double radius,
    required void Function(bool inShadowPass) onShadowPass,
  }) {
    final useProxy = pass == MeshDrawPass.shadow && radius > 0 && radius <= maxShadowProxyRadius;
    onShadowPass(useProxy);
    return useProxy ? _shadowProxySelection : MeshDrawSelection.all;
  }

  /// Loads and caches the shared [VoxelGeometry] shader library.
  static Future<VoxelGeometry> load() => _shared ??= _load().catchError((Object error, StackTrace stack) {
    _shared = null;
    Error.throwWithStackTrace(error, stack);
  });

  static Future<VoxelGeometry> _load() async {
    gpu.ShaderLibrary? library;
    try {
      final assetKey = await gpu.resolveShaderBundleKey('voxel', package: 'voxel_scene');
      library = await gpu.loadShaderLibraryAsync(assetKey);
    } on Object {
      // Host app has no generated 'voxel' shader bundle index; fall back to
      // the prebundled package shader library.
    }
    library ??= await gpu.loadShaderLibraryAsync('packages/voxel_scene/assets/shaders/voxel.shaderbundle');
    if (library == null) {
      throw StateError('Voxel shader library could not be loaded.');
    }
    for (final name in const ['VoxelFaces', 'VoxelFacesDepth', 'VoxelRounded', 'VoxelRoundedDepth']) {
      if (library[name] == null) {
        throw StateError(
          'voxel.shaderbundle does not contain compatible $name shader; '
          'recompile with `fvm dart tool/build_shaders.dart`.',
        );
      }
    }
    return VoxelGeometry._(library);
  }

  static const _corner = VertexBufferDescriptor(
    strideInBytes: 4,
    attributes: [VertexAttributeDescriptor(name: 'corner_code', format: gpu.VertexFormat.float32)],
  );
  static const _faces = VertexLayoutDescriptor(
    buffers: [
      _corner,
      VertexBufferDescriptor(
        strideInBytes: 12,
        stepMode: gpu.VertexStepMode.instance,
        attributes: [VertexAttributeDescriptor(name: 'face_record', format: gpu.VertexFormat.float32x3)],
      ),
    ],
  );

  /// Vertex layout for instanced rounded-box voxel geometry.
  static const roundedVertexLayout = VertexLayoutDescriptor(
    buffers: [
      VertexBufferDescriptor(
        strideInBytes: 24,
        attributes: [
          VertexAttributeDescriptor(name: 'box_anchor', format: gpu.VertexFormat.float32x3),
          VertexAttributeDescriptor(name: 'box_normal', format: gpu.VertexFormat.float32x3, offsetInBytes: 12),
        ],
      ),
      VertexBufferDescriptor(
        strideInBytes: 12,
        stepMode: gpu.VertexStepMode.instance,
        attributes: [VertexAttributeDescriptor(name: 'face_record', format: gpu.VertexFormat.float32x3)],
      ),
    ],
  );
  static final _regionAabb = vm.Aabb3.minMax(vm.Vector3.all(-.5), vm.Vector3.all(voxelRegionSize + .5));
  static final _regionSphere = vm.Sphere.centerRadius(
    vm.Vector3.all(voxelRegionSize / 2),
    (voxelRegionSize + 1) * 0.866025404,
  );
  static bool _isBox(VoxelMeshKind kind) => kind == VoxelMeshKind.roundedCubes;

  /// Updates the bevel corner [radius] on [geometry] if it is a voxel batch.
  void setCornerRadius(Geometry geometry, double radius) {
    if (geometry is _VoxelBatch) geometry.radius = radius;
  }

  /// Returns the rounded-box draw selector for [geometry], or `null` if not
  /// applicable.
  MeshDrawSelector? drawSelectorFor(Geometry geometry) =>
      geometry is _VoxelBatch && geometry.kind == VoxelMeshKind.roundedCubes ? geometry.drawSelector : null;

  /// Advances the GPU record store frame counter to reclaim retired buffers.
  void advanceFrame() => _recordStore.advanceFrame();

  /// Releases any pooled GPU buffer lease owned by [geometry].
  void releaseGeometry(Geometry geometry) {
    if (geometry is _VoxelBatch) {
      _recordStore.release(geometry._lease);
      geometry._lease = null;
    }
  }

  /// Releases pooled GPU buffer leases for all primitives under [node].
  void releaseNode(Node node) {
    for (final child in node.children) {
      final mesh = child.mesh;
      if (mesh == null) continue;
      for (final primitive in mesh.primitives) {
        releaseGeometry(primitive.geometry);
      }
    }
  }

  /// Trims unused pooled GPU buffers down to at most [maxBytes].
  void trimBufferPool({int maxBytes = 4 * 1024 * 1024}) => _recordStore.trim(maxBytes: maxBytes);

  /// Uploads [part] and creates a renderable [Geometry] with optional corner
  /// [radius].
  Geometry create(VoxelMeshPart part, {double radius = 0}) {
    final rounded = _isBox(part.kind);
    final layout = rounded ? roundedVertexLayout : _faces;
    final depthShader = _library[rounded ? 'VoxelRoundedDepth' : 'VoxelFacesDepth']!;
    final uploaded = _recordStore.uploadPart(part);
    final batch = _VoxelBatch(part.count, part.kind, radius, uploaded.lease, layout, depthShader)
      ..setVertexLayout(layout, bindsModelTransform: false)
      ..setVertexShader(_library[rounded ? 'VoxelRounded' : 'VoxelFaces']!)
      // ignore: invalid_use_of_internal_member
      ..setVertexStreams(uploaded.vertexStreams, uploaded.vertexCount)
      ..setIndices(uploaded.indices, gpu.IndexType.int16)
      ..setLocalBounds(_regionAabb, _regionSphere);
    return batch;
  }
}

typedef _ShaderSlots = ({scene_gpu.UniformSlot frameInfo, scene_gpu.UniformSlot transform});

/// Like the engine's billboard geometry, the batch owns an instance stream
/// and receives its model matrix as a uniform. This avoids a Matrix4 object
/// and 80-byte transform/color record for every individual block.
final class _VoxelBatch extends Geometry {
  factory _VoxelBatch(
    int count,
    VoxelMeshKind kind,
    double radius,
    PooledBufferLease<scene_gpu.DeviceBuffer>? lease,
    VertexLayoutDescriptor layout,
    scene_gpu.Shader depthShader,
  ) {
    final transform = Float32List(20);
    final frame = Float32List(20);
    return _VoxelBatch._(
      count,
      kind,
      radius,
      lease,
      layout,
      depthShader,
      transform,
      ByteData.sublistView(transform),
      frame,
      ByteData.sublistView(frame),
    );
  }

  _VoxelBatch._(
    this.count,
    this.kind,
    this.radius,
    this._lease,
    this._layout,
    this._depthShader,
    this._transform,
    this._transformBytes,
    this._frame,
    this._frameBytes,
  );
  static final _uniformSlots = Expando<_ShaderSlots>('voxelUniformSlots');
  static _ShaderSlots _slotsFor(gpu.Shader shader) => _uniformSlots[shader] ??= (
    frameInfo: shader.getUniformSlot('FrameInfo'),
    transform: shader.getUniformSlot('VoxelTransform'),
  );

  final VoxelMeshKind kind;
  PooledBufferLease<scene_gpu.DeviceBuffer>? _lease;
  final VertexLayoutDescriptor _layout;
  final scene_gpu.Shader _depthShader;
  bool _inShadowProxyPass = false;
  double radius;

  @override
  VertexLayoutDescriptor? get defaultVertexLayout => _layout;

  @override
  ({scene_gpu.Shader shader, VertexLayoutDescriptor layout})? get depthOnlyVertex =>
      (shader: _depthShader, layout: _layout);

  MeshDrawSelection drawSelector(MeshDrawContext context) => VoxelGeometry.selectRoundedDraw(
    context.pass,
    radius: radius,
    onShadowPass: (inShadowPass) => _inShadowProxyPass = inShadowPass,
  );

  final int count;
  final Float32List _transform;
  final ByteData _transformBytes;
  final Float32List _frame;
  final ByteData _frameBytes;

  // RenderPass is intentionally absent from flutter_scene's public GPU
  // facade. Accept its backend-specific type at this narrow override seam;
  // The engine's batch-buffer bind is contained here as a version-sensitive
  // seam until it is exposed for third-party Geometry subclasses.
  @override
  void bind(
    scene_gpu.RenderPass pass,
    TransientWriter transientsBuffer,
    vm.Matrix4 modelTransform,
    vm.Matrix4 cameraTransform,
    vm.Vector3 cameraPosition, {
    gpu.Shader? shaderOverride,
    double depthBias = 0,
  }) {
    // Same bind used by Flutter Scene's own BillboardGeometry. Keep this
    // adapter isolated and exercise color/depth/shadows after engine upgrades.
    // ignore: invalid_use_of_internal_member
    bindGeometryBuffers(pass);
    _frame.setAll(0, cameraTransform.storage);
    _frame[16] = cameraPosition.x;
    _frame[17] = cameraPosition.y;
    _frame[18] = cameraPosition.z;
    _frame[19] = depthBias;
    _transform.setAll(0, modelTransform.storage);
    final activeRadius = _inShadowProxyPass ? 0.0 : radius;
    _inShadowProxyPass = false;
    _transform[16] = activeRadius;
    _transform[17] = 0;
    _transform[18] = 0;
    final slots = _slotsFor(shaderOverride ?? vertexShader);
    pass.bindUniform(slots.frameInfo, transientsBuffer.emplace(_frameBytes));
    pass.bindUniform(slots.transform, transientsBuffer.emplace(_transformBytes));
  }

  @override
  void draw(scene_gpu.RenderPass pass, {int instanceCount = 1}) => super.draw(pass, instanceCount: count);
}
