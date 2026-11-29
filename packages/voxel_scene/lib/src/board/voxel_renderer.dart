import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show Color, Size;

import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/worker.dart';

import 'voxel_cold_cache.dart';
import 'voxel_geometry.dart';
import 'voxel_lod_recovery.dart';
import 'voxel_region_heap.dart';
import 'voxel_renderer_config.dart';
import 'voxel_renderer_profile.dart';

/// Retained scene nodes keep Flutter rebuilds independent of world size.
/// Storage chunks (16³), mesh regions (32³), and LOD are separate decisions.
final class VoxelRenderer {
  VoxelRenderer({
    required this.model,
    required this.worker,
    this.parallelPreparation = false,
    required this.onError,
    required this.geometry,
    required this.material,
    required this.onWorkAvailable,
    this.renderColors = const {},
    this._shape = const VoxelBlockShape(),
    this._roundingShading = false,
    this.editCoalesceInterval = Duration.zero,
    this.config = VoxelRendererConfig.defaults,
  }) : _coldCache = VoxelColdCache(config: config),
       _lod = VoxelLodRecovery(config: config) {
    _updateMaterialParams();
    _positionRoot();
    final regionStart = preparationNowMicros();
    _syncRegions();
    _profile.regionSyncMicros = preparationNowMicros() - regionStart;
    _preparing = parallelPreparation && _regions.length >= 16;
    _peakMeshConcurrency = _preparing ? 2 : 1;
  }

  static const highMeshBudgetBytes = 64 * 1024 * 1024;
  static const lowMeshBudgetBytes = 32 * 1024 * 1024;

  /// Platform-aware resident mesh memory ceiling (32 MiB on Web, 64 MiB on native).
  static int get meshBudgetBytes => VoxelRendererConfig.defaults.meshBudgetBytes;
  static const maxReadyMeshes = 4;
  static const maxPreparationMeshes = 16;
  static const readyMeshBudgetBytes = 8 * 1024 * 1024;
  static const uploadBudgetMicros = 2500;
  static const _supportedDetailSteps = [1, 2, 4, 8, 16, 32];

  final VoxelModel model;
  final VoxelGeometry geometry;
  final Map<int, int> renderColors;
  final VoxelWorker worker;
  final bool parallelPreparation;
  final Duration editCoalesceInterval;
  final VoxelRendererConfig config;
  final void Function(Object error) onError;
  final void Function() onWorkAvailable;
  final root = Node();
  final PreprocessedMaterial material;

  final _profile = VoxelRendererProfile();
  final VoxelColdCache _coldCache;
  final VoxelLodRecovery _lod;
  final Map<int, VoxelRegion> _regions = HashMap();
  final _queue = VoxelRegionHeap();
  final _uploads = ListQueue<VoxelUpload>();
  final _clock = Stopwatch()..start();

  bool _preparing = false;
  int _peakMeshConcurrency = 1;
  int get _meshConcurrency => _preparing ? 2 : 1;
  int get _readyMeshLimit => _preparing ? config.maxPreparationMeshes : config.maxReadyMeshes;

  VoxelBlockShape _shape;
  VoxelBlockShape get shape => _shape;
  bool _roundingShading;
  bool get roundingShading => _roundingShading;

  int get _maxDetailStep => shape.cornerRadius > 0 ? 16 : 32;
  int _residentBytes = 0;
  int _discardedJobs = 0, _peakMeshBytes = 0;
  int? _forcedDetailStep;
  bool _visibilityEnabled = true;
  bool _jointShadingEnabled = true;
  double _refreshIn = 0;
  int _inFlightJobs = 0;
  bool get _busy => _inFlightJobs > 0;
  bool get _lodSettled => !_busy && _uploads.isEmpty && _queue.isEmpty;
  bool _disposed = false, _failed = false;
  int _pendingUploadBytes = 0, _peakPendingUploadBytes = 0;
  int _peakReadyMeshes = 0, _backpressureDrops = 0;
  bool _uploadBackpressured = false;
  double? _uploadUsPerByte;
  vm.Vector3? _lastEye, _lastForward;
  bool? _lastOrthographic;
  double? _lastOrthoPixelScale, _lastOrthoScaleX;
  double? _lastOrthoOffsetX, _lastOrthoOffsetY;
  double? _lastOrthoDepthScale, _lastOrthoDepthOffset;

  int get regionCount => _regions.length;

  void setRoundingShading(bool value) {
    if (_roundingShading == value) return;
    _roundingShading = value;
    _updateMaterialParams();
    onWorkAvailable();
  }

  Map<String, Object?> get measurementStats {
    var residentRegions = 0;
    var visibleRegions = 0;
    var shadowOnlyRegions = 0;
    var deferredRegions = 0;
    var dirtyRegions = 0;
    var dirtyNeededRegions = 0;
    var residentFaces = 0;
    var residentTriangles = 0;
    final lodCounts = {for (final step in _supportedDetailSteps) '$step': 0};
    for (final region in _regions.values) {
      if (region.renderedStep > 0) {
        residentRegions++;
        final key = '${region.renderedStep}';
        if (lodCounts.containsKey(key)) lodCounts[key] = lodCounts[key]! + 1;
      }
      if (region.visible) visibleRegions++;
      if (region.needed && !region.visible) shadowOnlyRegions++;
      if (!region.needed) deferredRegions++;
      if (region.dirty) {
        dirtyRegions++;
        if (region.needed) dirtyNeededRegions++;
      }
      residentFaces += region.faces;
      residentTriangles += region.triangles;
    }
    return {
      ..._profile.toStatsMap(),
      'regions': _regions.length,
      'visibilityEnabled': _visibilityEnabled,
      'jointCoreFraction': material.parameters.getFloat('core_fraction'),
      ...model.storageStats,
      ...worker.measurementStats,
      'meshConcurrency': _meshConcurrency,
      'peakMeshConcurrency': _peakMeshConcurrency,
      'residentMeshBytesEstimate': _residentBytes,
      'peakLiveMeshBytesEstimate': _peakMeshBytes,
      'residentRegions': residentRegions,
      'visibleRegions': visibleRegions,
      'shadowOnlyRegions': shadowOnlyRegions,
      'deferredRegions': deferredRegions,
      'coldCacheRegions': _coldCache.totalRegions,
      'smallMeshCacheRegions': _coldCache.smallRegions,
      'smallMeshCacheBytesEstimate': _coldCache.smallBytes,
      'coldCacheBytesEstimate': _coldCache.totalBytes(),
      'meshEvictions': _coldCache.evictions,
      'discardedMeshJobs': _discardedJobs,
      'pendingUploadBytesEstimate': _pendingUploadBytes,
      'peakPendingUploadBytesEstimate': _peakPendingUploadBytes,
      'readyMeshResults': _uploads.length,
      'readyMeshLimit': _readyMeshLimit,
      'peakReadyMeshResults': _peakReadyMeshes,
      'meshBackpressureDrops': _backpressureDrops,
      'dirtyRegions': dirtyRegions,
      'dirtyNeededRegions': dirtyNeededRegions,
      'lodBias': _lod.bias,
      'forcedDetailStep': _forcedDetailStep,
      'meshJobsInFlight': _inFlightJobs,
      'cubeSize': shape.cubeSize,
      'cubeCornerRadius': shape.cubeCornerRadius,
      'effectiveRoundingShading': roundingShading,
      'cellPitch': shape.cubeSize,
      'blockCount': model.blockCount,
      'residentFaces': residentFaces,
      'residentTriangles': residentTriangles,
      'lodSteps': lodCounts,
    };
  }

  bool get isIdle =>
      _lastEye != null &&
      _refreshIn > 0 &&
      !_busy &&
      _uploads.isEmpty &&
      _queue.isEmpty &&
      !_regions.values.any((region) => region.needed && region.dirty);

  /// Whether the currently needed surface for this cell includes the latest edit.
  /// Offscreen/empty regions do not keep presentation-only arrivals alive.
  bool isSurfaceCurrent(VoxelCell cell) {
    final rx = cell.x ~/ voxelRegionSize;
    final ry = cell.y ~/ voxelRegionSize;
    final rz = cell.z ~/ voxelRegionSize;
    if (rx < 0 || ry < 0 || rz < 0) return true;
    final region = _regions[PackedChunkKey.fromCoords(rx, ry, rz).raw];
    return region == null || !region.needed || !region.dirty;
  }

  void _positionRoot() {
    root.scale = vm.Vector3.all(shape.pitch);
    root.position = vm.Vector3(-shape.extent(model.width) / 2, 0, -shape.extent(model.depth) / 2);
    for (final region in _regions.values) {
      _updateBounds(region);
    }
  }

  VoxelRegion _createRegion(ChunkKey key) {
    final region = VoxelRegion(key);
    _updateBounds(region);
    return region;
  }

  void _updateBounds(VoxelRegion region) {
    final key = region.key, pitch = shape.pitch;
    region.center.setValues(
      (key.x * 32 + 16) * pitch - shape.extent(model.width) / 2,
      (key.y * 32 + 16) * pitch,
      (key.z * 32 + 16) * pitch - shape.extent(model.depth) / 2,
    );
    region.half.setValues(
      math.min(32, model.width - key.x * 32) * pitch / 2,
      math.min(32, model.height - key.y * 32) * pitch / 2,
      math.min(32, model.depth - key.z * 32) * pitch / 2,
    );
    region.boundCenter.setValues(
      key.x * 32 * pitch - shape.extent(model.width) / 2 + region.half.x,
      key.y * 32 * pitch + region.half.y,
      key.z * 32 * pitch - shape.extent(model.depth) / 2 + region.half.z,
    );
    // An inset joint reaches into the first supporting cube of the next
    // region. Keep it in both CPU visibility and GPU bounds at every radius.
    region.half
      ..x += .5
      ..y += .5
      ..z += .5;
  }

  void _syncRegions() {
    final wanted = HashSet<int>();
    for (final key in model.chunkKeys) {
      wanted.add(PackedChunkKey.fromCoords(key.x >> 1, key.y >> 1, key.z >> 1).raw);
    }
    for (final packed in _regions.keys.toList()) {
      if (wanted.contains(packed)) continue;
      final region = _regions.remove(packed)!;
      _queue.remove(region);
      _release(region);
    }
    for (final packed in wanted) {
      _regions.putIfAbsent(packed, () => _createRegion(PackedChunkKey(packed).toChunkKey));
    }
    _refreshIn = 0;
  }

  bool _regionNeeded(ChunkKey key) {
    if (key.x < 0 || key.y < 0 || key.z < 0) return false;
    final baseX = key.x * 2, baseY = key.y * 2, baseZ = key.z * 2;
    for (var dy = 0; dy < 2; dy++) {
      for (var dz = 0; dz < 2; dz++) {
        for (var dx = 0; dx < 2; dx++) {
          if (model.hasChunkAt(baseX + dx, baseY + dy, baseZ + dz)) return true;
        }
      }
    }
    return false;
  }

  void invalidate(VoxelChange change) {
    if (_disposed) return;
    // An edit can remove the expensive geometry that caused a failed probe.
    // Camera motion alone deliberately does not clear this latch.
    _lod.onGeometryEdited();
    if (change.reset) {
      _failed = false;
      for (final region in _regions.values) {
        _release(region);
      }
      _regions.clear();
      _queue.clear();
      _residentBytes = 0;
    }
    if (change.resized || change.reset) {
      _positionRoot();
      _syncRegions();
      for (final region in _regions.values) {
        _dirty(region);
      }
    } else {
      final invalidation = VoxelMeshInvalidation(model, change);
      for (final key in invalidation.regions) {
        if (key.x < 0 || key.y < 0 || key.z < 0) continue;
        final packed = PackedChunkKey.fromKey(key).raw;
        if (_regionNeeded(key)) {
          final region = _regions[packed];
          if (region == null) {
            _dirty(_regions[packed] = _createRegion(key));
          } else if (invalidation.affects(key, step: _invalidationStep(region), rounded: shape.cornerRadius > 0)) {
            _dirty(region);
          }
        } else {
          final removed = _regions.remove(packed);
          if (removed != null) {
            _queue.remove(removed);
            _release(removed);
          }
        }
      }
      _refreshIn = 0;
    }
  }

  int _invalidationStep(VoxelRegion region) {
    var step = math.max(region.step, math.max(region.renderedStep, region.inFlightStep));
    for (final upload in _uploads) {
      if (identical(upload.region, region)) step = math.max(step, upload.step);
    }
    return step;
  }

  /// Update positive radius through uniforms. Crossing radius zero changes
  /// topology and expires stale worker jobs and staged uploads through the
  /// region revision.
  void setShape(VoxelBlockShape value) {
    if (_shape == value) return;
    final topologyChanged = (_shape.cornerRadius > 0) != (value.cornerRadius > 0);
    _shape = value;
    if (topologyChanged) {
      _lod.onGeometryEdited();
      _syncRegions();
      for (final region in _regions.values) {
        _dirty(region);
      }
    }
    void updateRadius(Node node) {
      for (final child in node.children) {
        final primitive = child.mesh?.primitives.single;
        if (primitive != null) {
          geometry.setCornerRadius(primitive.geometry, value.cornerRadius);
        }
      }
    }

    for (final region in _regions.values) {
      if (region.node != null) updateRadius(region.node!);
    }
    for (final upload in _uploads) {
      updateRadius(upload.node);
    }
    _updateMaterialParams();
    _positionRoot();
    _refreshIn = 0;
    onWorkAvailable();
  }

  void _dirty(VoxelRegion region) {
    region.revision++;
    region.dirty = true;
    if (region.needed) _queue.put(region);
  }

  /// Diagnostic override for a controlled comparison; null restores view LOD.
  void setDetailStep(int? value) {
    if (value != null && !_supportedDetailSteps.contains(value)) {
      throw ArgumentError.value(value, 'value', 'Unsupported detail step');
    }
    if (_forcedDetailStep == value) return;
    _forcedDetailStep = value;
    _refreshIn = 0;
  }

  /// Measurement-only ablation; normal application rendering keeps this on.
  void setVisibilityEnabled(bool enabled) {
    if (_visibilityEnabled == enabled) return;
    _visibilityEnabled = enabled;
    _refreshIn = 0;
    onWorkAvailable();
  }

  /// Diagnostic switch: remove joint shading cost without changing occupancy.
  void setJointShadingEnabled(bool enabled) {
    if (_jointShadingEnabled == enabled) return;
    _jointShadingEnabled = enabled;
    _updateMaterialParams();
    onWorkAvailable();
  }

  void _updateMaterialParams() {
    material.parameters
      ..setFloat('rounded_surface', roundingShading ? 1 : 0)
      ..setFloat('core_fraction', _jointShadingEnabled ? 1 / shape.pitch : 1)
      ..setColor('filler_color', const Color(0xFF48505A));
  }

  Mesh _createPartMesh(Geometry meshGeometry) {
    final mesh = Mesh(meshGeometry, material);
    mesh.primitives.single.drawSelector = geometry.drawSelectorFor(meshGeometry);
    return mesh;
  }

  void tick(Camera camera, Size viewport, double dt, vm.Vector3 lightTravel) {
    if (_disposed || _failed) return;
    geometry.advanceFrame();
    if (_lod.consumeReadyProbe(
      settled: _lodSettled,
      hasForcedStep: _forcedDetailStep != null,
      residentBytes: _residentBytes,
    )) {
      _refreshIn = 0;
    }
    _refreshIn -= dt;
    final eye = camera.position, forward = camera.forward;
    final projection = camera.projection;
    final matrix = projection.getProjectionMatrixForViewport(viewport).storage;
    final orthographic = matrix[15].abs() > .5;
    final orthoPixelScale = viewport.height * matrix[5].abs() * .5;
    final projectionChanged =
        orthographic != _lastOrthographic ||
        (orthographic &&
            (orthoPixelScale != _lastOrthoPixelScale ||
                matrix[0] != _lastOrthoScaleX ||
                matrix[12] != _lastOrthoOffsetX ||
                matrix[13] != _lastOrthoOffsetY ||
                matrix[10] != _lastOrthoDepthScale ||
                matrix[14] != _lastOrthoDepthOffset));
    final moved =
        _lastEye == null ||
        eye.distanceToSquared(_lastEye!) > 16 * shape.pitch * shape.pitch ||
        forward.dot(_lastForward!) < 0.9995;
    if (_refreshIn <= 0 || moved || projectionChanged) {
      _refreshIn = 0.2;
      _lastEye = eye;
      _lastForward = forward;
      _lastOrthographic = orthographic;
      _lastOrthoPixelScale = orthoPixelScale;
      _lastOrthoScaleX = matrix[0];
      _lastOrthoOffsetX = matrix[12];
      _lastOrthoOffsetY = matrix[13];
      _lastOrthoDepthScale = matrix[10];
      _lastOrthoDepthOffset = matrix[14];
      _refreshRegions(camera, viewport, eye, projection, orthographic, orthoPixelScale, lightTravel);
    }
    _uploadMeshes();
    _dispatchNext();
    if (isIdle) _preparing = false;
    _lod.update(
      settled: _lodSettled,
      hasForcedStep: _forcedDetailStep != null,
      residentBytes: _residentBytes,
      onProbeReady: () {
        if (_disposed) return;
        _refreshIn = 0;
        onWorkAvailable();
      },
    );
  }

  void _refreshRegions(
    Camera camera,
    Size viewport,
    vm.Vector3 eye,
    CameraProjection projection,
    bool orthographic,
    double orthoPixelScale,
    vm.Vector3 lightTravel,
  ) {
    final visibility = _visibilityEnabled ? VoxelFrustum(camera.getFrustum(viewport), lightTravel) : null;
    final light = lightTravel.normalized();
    final pitch = shape.pitch;
    final regionRadius = 16 * math.sqrt(3) * pitch;
    final pixelScale = orthographic
        ? orthoPixelScale
        : projection is PerspectiveProjection
        ? viewport.height / (2 * math.tan(projection.fovRadiansY / 2))
        : viewport.height;
    final nowSeconds = _clock.elapsedMicroseconds / 1e6;
    for (final region in _regions.values) {
      final dx = region.center.x - eye.x;
      final dy = region.center.y - eye.y;
      final dz = region.center.z - eye.z;
      final deltaLength = math.sqrt(dx * dx + dy * dy + dz * dz);
      final distance = math.max(1.0, deltaLength - regionRadius);
      final half = region.half, boundCenter = region.boundCenter;
      final padding = 8 * pitch + deltaLength * 0.04;
      region.visible = visibility?.sees(boundCenter, half) ?? true;
      final needed =
          visibility == null ||
          visibility.sees(boundCenter, half, padding: padding) ||
          visibility.castsIntoView(
            boundCenter,
            half,
            maxTravel: light.y < -1e-6
                ? math.max(0, boundCenter.y + half.y + 0.35) / -light.y
                : (model.width + model.height + model.depth) * pitch,
            padding: padding,
          );
      if (needed) {
        _coldCache.remove(region);
      } else {
        _coldCache.markCold(region, nowSeconds);
      }
      region.needed = needed;
      if (!needed) continue;
      final pixels = pixelScale / (orthographic ? 1 : distance) / (1 << _lod.bias);
      final requestedStep =
          _forcedDetailStep ??
          (pixels >= 1.5
              ? 1
              : pixels >= 0.75
              ? 2
              : pixels >= 0.35
              ? 4
              : pixels >= 0.175
              ? 8
              : pixels >= 0.0875
              ? 16
              : 32);
      final step = math.min(_maxDetailStep, requestedStep);
      if (region.step != step) {
        region.step = step;
        region.revision++;
        region.dirty = true;
      }
      region.priority = distance + (region.visible ? 0 : 1e7);
      if (region.renderedStep > 0 && region.step > region.renderedStep) {
        region.priority -= 1e8;
      }
    }
    _queue.rebuild(_regions.values.where((r) => r.needed && r.dirty && !r.inFlight));
    _trimCold();
  }

  void _trimCold({int extraBytes = 0}) {
    _coldCache.trim(
      nowSeconds: _clock.elapsedMicroseconds / 1e6,
      residentBytes: () => _residentBytes,
      onEvict: _release,
      onExpiryTick: () {
        if (_disposed) return;
        _trimCold();
        onWorkAvailable();
      },
      extraBytes: extraBytes,
    );
  }

  void _release(VoxelRegion region) {
    _coldCache.remove(region);
    if (region.node != null) {
      root.remove(region.node!);
      geometry.releaseNode(region.node!);
    }
    _residentBytes -= region.bytes;
    region.node = null;
    region.bytes = region.faces = region.triangles = region.renderedStep = 0;
    region.dirty = true;
  }

  bool _admitUpload(VoxelUpload upload, {bool includePending = false}) {
    final region = upload.region;
    final pendingDelta = includePending ? _uploads.fold<int>(0, (n, ready) => n + ready.bytes - ready.region.bytes) : 0;
    _trimCold(extraBytes: pendingDelta + upload.bytes - region.bytes);
    if (_residentBytes + pendingDelta - region.bytes + upload.bytes <= config.meshBudgetBytes) {
      return true;
    }
    if (_forcedDetailStep != null || upload.step == _maxDetailStep) {
      _failed = true;
      onError(StateError('Required geometry exceeds mesh cache budget.'));
      return false;
    }
    _lod.onPressure();
    _refreshIn = 0;
    _dirty(region);
    return false;
  }

  void _removeUpload(VoxelUpload upload, {bool retry = false}) {
    _uploads.remove(upload);
    if (!identical(upload.region.node, upload.node)) {
      geometry.releaseNode(upload.node);
    }
    _pendingUploadBytes -= upload.bytes;
    _uploadBackpressured = false;
    upload.region.inFlight = false;
    upload.region.inFlightStep = 0;
    if (retry && identical(_regions[upload.region.packedKey], upload.region) && upload.region.needed) {
      _queue.put(upload.region);
    }
  }

  void _pruneUploads() {
    if (_uploads.isEmpty) return;
    List<VoxelUpload>? stale;
    for (final upload in _uploads) {
      if (!identical(_regions[upload.region.packedKey], upload.region) ||
          upload.region.revision != upload.revision ||
          !upload.region.needed) {
        (stale ??= <VoxelUpload>[]).add(upload);
      }
    }
    if (stale == null) return;
    for (final upload in stale) {
      _removeUpload(upload, retry: true);
    }
  }

  void _uploadMeshes() {
    if (_uploads.isEmpty) return;
    final watch = Stopwatch()..start();
    var uploadedThisSlice = 0;
    try {
      while (_uploads.isNotEmpty && !_failed) {
        final upload = _uploads.first;
        final region = upload.region;
        if (!identical(_regions[region.packedKey], region) || region.revision != upload.revision || !region.needed) {
          _removeUpload(upload, retry: true);
          continue;
        }
        final now = preparationNowMicros();
        if (!upload.started) {
          if (!_admitUpload(upload)) {
            _removeUpload(upload, retry: true);
            return;
          }
          _profile.uploadWaitMicros += now - upload.queuedAt;
          upload.started = true;
        } else {
          _profile.uploadSliceWaitMicros += now - upload.lastYield;
          if (upload.nextPart == upload.parts.length) {
            _profile.emptyCompletions++;
          }
        }
        _profile.uploadSlices++;
        while (upload.nextPart < upload.parts.length) {
          final part = upload.parts[upload.nextPart];
          if (uploadedThisSlice > 0 &&
              _uploadUsPerByte != null &&
              watch.elapsedMicroseconds + part.gpuBytes * _uploadUsPerByte! > config.uploadBudgetMicros) {
            upload.lastYield = preparationNowMicros();
            return;
          }
          upload.nextPart++;
          final partStart = watch.elapsedMicroseconds;
          final meshGeometry = geometry.create(part, radius: shape.cornerRadius);
          upload.node.add(
            Node(mesh: _createPartMesh(meshGeometry))
              ..shadowStatic = true
              ..shadowCastingMode = ShadowCastingMode.on,
          );
          final partMicros = watch.elapsedMicroseconds - partStart;
          if (part.gpuBytes > 0 && partMicros > 0) {
            final sample = partMicros / part.gpuBytes;
            final prev = _uploadUsPerByte;
            _uploadUsPerByte = prev == null ? sample : prev * 0.75 + sample * 0.25;
          }
          uploadedThisSlice++;
          upload.uploadedBytes += part.gpuBytes;
          _peakMeshBytes = math.max(_peakMeshBytes, _residentBytes + upload.uploadedBytes);
          if (watch.elapsedMicroseconds >= config.uploadBudgetMicros && upload.nextPart < upload.parts.length) {
            upload.lastYield = preparationNowMicros();
            return;
          }
        }
        upload.node.position = vm.Vector3(region.key.x * 32.0, region.key.y * 32.0, region.key.z * 32.0);
        if (region.node != null) {
          root.remove(region.node!);
          geometry.releaseNode(region.node!);
        }
        _residentBytes += upload.bytes - region.bytes;
        region.bytes = upload.bytes;
        var faces = 0, triangles = 0;
        for (final p in upload.parts) {
          faces += p.faceCount;
          triangles += p.triangleCount;
        }
        region.faces = faces;
        region.triangles = triangles;
        region.renderedStep = upload.step;
        region.node = upload.parts.isEmpty ? null : upload.node;
        if (region.node != null) root.add(region.node!);
        region.dirty = false;
        _removeUpload(upload);
        _profile.lastCommitMicros = preparationNowMicros();
        if (watch.elapsedMicroseconds >= config.uploadBudgetMicros) {
          return;
        }
      }
    } finally {
      _profile.uploadCpuMicros += voxelPreparationProfiling ? watch.elapsedMicroseconds : 0;
    }
  }

  void _dispatchNext() {
    List<VoxelRegion>? deferred;
    try {
      while (true) {
        if (_disposed ||
            _failed ||
            _inFlightJobs >= _meshConcurrency ||
            _uploadBackpressured ||
            _refreshIn <= 0 ||
            _uploads.length + _inFlightJobs >= _readyMeshLimit ||
            _pendingUploadBytes >= config.readyMeshBudgetBytes) {
          return;
        }
        final nowMicros = _clock.elapsedMicroseconds;
        VoxelRegion? candidate;
        while ((candidate = _queue.pop()) != null) {
          final region = candidate!;
          if (!identical(_regions[region.packedKey], region) || !region.dirty || !region.needed) {
            continue;
          }
          final coalesceMicros = editCoalesceInterval.inMicroseconds;
          if (coalesceMicros > 0 &&
              !_preparing &&
              region.renderedStep > 0 &&
              region.step == region.renderedStep &&
              region.lastDispatchedMicros > 0 &&
              nowMicros - region.lastDispatchedMicros < coalesceMicros) {
            (deferred ??= <VoxelRegion>[]).add(region);
            continue;
          }
          break;
        }
        final region = candidate;
        if (region == null) return;
        _lod.cancel();
        _inFlightJobs++;
        region.inFlight = true;
        region.lastDispatchedMicros = nowMicros;
        final revision = region.revision, step = region.step;
        region.inFlightStep = step;
        final setupStart = preparationNowMicros();
        final job = VoxelMeshJob(
          region: region.key,
          chunks: model.regionChunks(region.key, voxelRegionSize),
          width: model.width,
          height: model.height,
          depth: model.depth,
          step: step,
          renderColors: renderColors,
          rounded: shape.cornerRadius > 0,
        );
        _profile.jobSetupMicros += preparationNowMicros() - setupStart;
        _profile.dispatches++;
        final roundTripStart = preparationNowMicros();
        unawaited(
          worker
              .mesh(job)
              .then<void>(
                (parts) {
                  _profile.jobWallMicros += preparationNowMicros() - roundTripStart;
                  _inFlightJobs--;
                  if (_disposed || _failed) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    return;
                  }
                  if (!identical(_regions[region.packedKey], region) || region.revision != revision || !region.needed) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    _discardedJobs++;
                    if (identical(_regions[region.packedKey], region) && region.needed) {
                      _queue.put(region);
                    }
                    _dispatchNext();
                    onWorkAvailable();
                    return;
                  }
                  final bytes = parts.fold<int>(0, (sum, part) => sum + part.gpuBytes);
                  final upload = VoxelUpload(region, revision, step, parts, bytes, preparationNowMicros());
                  _pruneUploads();
                  if (!_admitUpload(upload, includePending: true)) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    _queue.put(region);
                    onWorkAvailable();
                    return;
                  }
                  if (_uploads.isNotEmpty && _pendingUploadBytes + bytes > config.readyMeshBudgetBytes) {
                    region.inFlight = false;
                    region.inFlightStep = 0;
                    _backpressureDrops++;
                    _uploadBackpressured = true;
                    _queue.put(region);
                    onWorkAvailable();
                    return;
                  }
                  _uploads.add(upload);
                  _pendingUploadBytes += bytes;
                  _peakPendingUploadBytes = math.max(_peakPendingUploadBytes, _pendingUploadBytes);
                  _peakReadyMeshes = math.max(_peakReadyMeshes, _uploads.length);
                  _dispatchNext();
                  onWorkAvailable();
                },
                onError: (Object error, StackTrace stack) {
                  _inFlightJobs--;
                  region.inFlight = false;
                  region.inFlightStep = 0;
                  if (_disposed) return;
                  _failed = true;
                  onError(error);
                },
              ),
        );
      }
    } finally {
      if (deferred != null) {
        for (final region in deferred) {
          if (identical(_regions[region.packedKey], region) && region.dirty && region.needed && !region.inFlight) {
            _queue.put(region);
          }
        }
      }
    }
  }

  void dispose() {
    _disposed = true;
    _coldCache.dispose();
    _lod.dispose();
    _clock.stop();
    worker.dispose();
    for (final upload in _uploads) {
      if (!identical(upload.region.node, upload.node)) {
        geometry.releaseNode(upload.node);
      }
    }
    _uploads.clear();
    _pendingUploadBytes = 0;
    _queue.clear();
    for (final region in _regions.values) {
      if (region.node != null) {
        root.remove(region.node!);
        geometry.releaseNode(region.node!);
      }
    }
    _regions.clear();
    geometry.trimBufferPool();
  }
}
