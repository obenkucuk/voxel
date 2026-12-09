import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show Size;

import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/spatial.dart';
import 'package:voxel_engine/worker.dart';

import 'voxel_cold_cache.dart';
import 'voxel_geometry.dart';
import 'voxel_lod_recovery.dart';
import 'voxel_material.dart';
import 'voxel_mesh_dispatcher.dart';
import 'voxel_region_heap.dart';
import 'voxel_renderer_config.dart';
import 'voxel_renderer_profile.dart';
import 'voxel_upload_queue.dart';

/// Retained scene nodes keep Flutter rebuilds independent of world size.
/// Storage chunks (16³), mesh regions (32³), and LOD are separate decisions.
final class VoxelRenderer {
  /// Creates a retained voxel renderer for [model] backed by [worker].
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
    _uploads = VoxelUploadQueue(geometry: geometry, config: config, profile: _profile);
    _dispatcher = VoxelMeshDispatcher(
      model: model,
      worker: worker,
      renderColors: renderColors,
      editCoalesceInterval: editCoalesceInterval,
      config: config,
      profile: _profile,
      queue: _queue,
      uploads: _uploads,
      clock: _clock,
    );
    _updateMaterialParams();
    _positionRoot();
    final regionStart = preparationNowMicros();
    _syncRegions();
    _profile.regionSyncMicros = preparationNowMicros() - regionStart;
    _dispatcher.initPreparation(_regions.length, parallelPreparation: parallelPreparation);
  }

  static const _supportedDetailSteps = [1, 2, 4, 8, 16, 32];

  /// The voxel model being rendered.
  final VoxelModel model;

  /// The geometry factory used to allocate and release voxel GPU batches.
  final VoxelGeometry geometry;

  /// The palette mapping voxel material IDs to packed render colors.
  final Map<int, int> renderColors;

  /// The background worker isolate that builds region meshes.
  final VoxelWorker worker;

  /// Whether initial preparation may dispatch two worker jobs concurrently.
  final bool parallelPreparation;

  /// Minimum interval between consecutive dispatches for recently edited regions.
  final Duration editCoalesceInterval;

  /// Budget, cache, and frame-slicing configuration for this renderer.
  final VoxelRendererConfig config;

  /// Callback invoked when meshing or budget admission encounters a fatal error.
  final void Function(Object error) onError;

  /// Callback invoked when new rendering or upload work needs a frame tick.
  final void Function() onWorkAvailable;

  /// Root scene graph node containing all resident region meshes.
  final root = Node();

  /// Shared material applied to all voxel mesh primitives.
  final Material material;

  final _profile = VoxelRendererProfile();
  final VoxelColdCache _coldCache;
  final VoxelLodRecovery _lod;
  final Map<int, VoxelRegion> _regions = HashMap();
  final _queue = VoxelRegionHeap();
  final _clock = Stopwatch()..start();
  late final VoxelUploadQueue _uploads;
  late final VoxelMeshDispatcher _dispatcher;

  VoxelBlockShape _shape;

  /// The current block pitch and corner-bevel shape.
  VoxelBlockShape get shape => _shape;
  bool _roundingShading;

  /// Whether rounded-surface normal shading is enabled in [material].
  bool get roundingShading => _roundingShading;
  int _dirtyNeededCount = 0;

  int get _maxDetailStep => shape.cornerRadius > 0 ? 16 : 32;
  int _residentBytes = 0;
  int? _forcedDetailStep;
  bool _visibilityEnabled = true;
  double _refreshIn = 0;
  bool _disposed = false, _failed = false;

  vm.Vector3? _lastEye, _lastForward;
  bool? _lastOrthographic;
  double? _lastOrthoPixelScale, _lastOrthoScaleX;
  double? _lastOrthoOffsetX, _lastOrthoOffsetY;
  double? _lastOrthoDepthScale, _lastOrthoDepthOffset;

  bool get _lodSettled => !_dispatcher.busy && _uploads.isEmpty && _queue.isEmpty;

  /// The number of active 32³ render regions currently tracked.
  int get regionCount => _regions.length;

  /// Enables or disables rounded-surface normal shading in [material].
  void setRoundingShading(bool value) {
    if (_roundingShading == value) return;
    _roundingShading = value;
    _updateMaterialParams();
    onWorkAvailable();
  }

  /// Snapshot of rendering, memory, LOD, and preparation telemetry counters.
  Map<String, Object?> get measurementStats => {
    ..._profile.toStatsMap(),
    'regions': _regions.length,
    'visibilityEnabled': _visibilityEnabled,
    ...model.storageStats,
    ...worker.measurementStats,
    'meshConcurrency': _dispatcher.concurrency,
    'peakMeshConcurrency': _dispatcher.peakConcurrency,
    'residentMeshBytesEstimate': _residentBytes,
    'peakLiveMeshBytesEstimate': _uploads.peakMeshBytes,
    ..._profile.collectRegionStats(_regions.values, _supportedDetailSteps),
    'coldCacheRegions': _coldCache.totalRegions,
    'smallMeshCacheRegions': _coldCache.smallRegions,
    'smallMeshCacheBytesEstimate': _coldCache.smallBytes,
    'coldCacheBytesEstimate': _coldCache.totalBytes(),
    'meshEvictions': _coldCache.evictions,
    'discardedMeshJobs': _dispatcher.discardedJobs,
    'pendingUploadBytesEstimate': _uploads.pendingBytes,
    'peakPendingUploadBytesEstimate': _uploads.peakPendingBytes,
    'readyMeshResults': _uploads.length,
    'readyMeshLimit': _dispatcher.readyMeshLimit,
    'peakReadyMeshResults': _uploads.peakReadyMeshes,
    'meshBackpressureDrops': _uploads.backpressureDrops,
    'lodBias': _lod.bias,
    'forcedDetailStep': _forcedDetailStep,
    'meshJobsInFlight': _dispatcher.inFlightJobs,
    'cubeSize': shape.cubeSize,
    'cubeCornerRadius': shape.cubeCornerRadius,
    'effectiveRoundingShading': roundingShading,
    'cellPitch': shape.cubeSize,
    'blockCount': model.blockCount,
  };

  /// Whether all needed regions are up to date with no pending jobs or uploads.
  bool get isIdle =>
      _lastEye != null &&
      _refreshIn > 0 &&
      !_dispatcher.busy &&
      _uploads.isEmpty &&
      _queue.isEmpty &&
      _dirtyNeededCount == 0;

  void _setRegionFlags(VoxelRegion region, {bool? dirty, bool? needed}) {
    final was = region.dirty && region.needed;
    if (dirty != null) region.dirty = dirty;
    if (needed != null) region.needed = needed;
    final now = region.dirty && region.needed;
    if (was != now) _dirtyNeededCount += now ? 1 : -1;
  }

  VoxelRegion? _removeRegion(int packed) {
    final removed = _regions.remove(packed);
    if (removed != null && removed.dirty && removed.needed) {
      _dirtyNeededCount--;
    }
    return removed;
  }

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
    List<int>? toRemove;
    for (final packed in _regions.keys) {
      if (!wanted.contains(packed)) (toRemove ??= <int>[]).add(packed);
    }
    if (toRemove != null) {
      for (final packed in toRemove) {
        final region = _removeRegion(packed)!;
        _queue.remove(region);
        _release(region);
      }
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

  /// Marks regions affected by [change] dirty and syncs added or removed regions.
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
      _dirtyNeededCount = 0;
      _queue.clear();
      _residentBytes = 0;
    }
    if (change.resized || change.reset) {
      _positionRoot();
      _syncRegions();
      for (final region in _regions.values) {
        _dirty(region, hard: true);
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
          final removed = _removeRegion(packed);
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
    final step = math.max(region.step, math.max(region.renderedStep, region.inFlightStep));
    return math.max(step, _uploads.maxStepFor(region));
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
        _dirty(region, hard: true);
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
    for (final upload in _uploads.entries) {
      updateRadius(upload.node);
    }
    _updateMaterialParams();
    _positionRoot();
    _refreshIn = 0;
    onWorkAvailable();
  }

  void _dirty(VoxelRegion region, {bool hard = false}) {
    region.revision++;
    if (hard) {
      region.formatEpoch++;
      region.consecutiveDiscards = 0;
    }
    _setRegionFlags(region, dirty: true);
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

  void _updateMaterialParams() {
    VoxelMaterial.setRoundingShading(material, roundingShading);
  }

  Node _buildPartNode(VoxelMeshPart part) {
    final meshGeometry = geometry.create(part, radius: shape.cornerRadius);
    final mesh = Mesh(meshGeometry, material);
    mesh.primitives.single.drawSelector = geometry.drawSelectorFor(meshGeometry);
    return Node(mesh: mesh)
      ..shadowStatic = true
      ..shadowCastingMode = ShadowCastingMode.on;
  }

  /// Advances visibility, LOD selection, GPU uploads, and worker dispatch for
  /// one frame.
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
    _drainUploads();
    _dispatchNext();
    if (isIdle) _dispatcher.preparing = false;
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
      _setRegionFlags(region, needed: needed);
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
        region.formatEpoch++;
        region.consecutiveDiscards = 0;
        _setRegionFlags(region, dirty: true);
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
    region.renderedRevision = -1;
    region.consecutiveDiscards = 0;
    if (identical(_regions[region.packedKey], region)) {
      _setRegionFlags(region, dirty: true);
    } else {
      region.dirty = true;
    }
  }

  bool _isActiveRegion(VoxelRegion region) => identical(_regions[region.packedKey], region);

  bool _canAcceptResult(VoxelRegion region, int revision, int formatEpoch, int step) {
    if (!_isActiveRegion(region) || !region.needed) return false;
    if (region.formatEpoch != formatEpoch || region.step != step) return false;
    if (region.revision == revision) return true;
    return region.consecutiveDiscards > 0 && revision > region.renderedRevision;
  }

  void _onStaleDiscard(VoxelRegion region, int revision, int formatEpoch, int step) {
    if (_isActiveRegion(region) &&
        region.needed &&
        region.formatEpoch == formatEpoch &&
        region.step == step &&
        region.revision != revision) {
      region.consecutiveDiscards++;
    }
  }

  bool _isValidUpload(VoxelUpload upload) =>
      _canAcceptResult(upload.region, upload.revision, upload.formatEpoch, upload.step);

  void _requeueIfNeeded(VoxelRegion region) {
    if (_isActiveRegion(region) && region.needed) _queue.put(region);
  }

  bool _admitUpload(VoxelUpload upload, {bool includePending = false}) {
    final region = upload.region;
    final pendingDelta = includePending ? _uploads.pendingDeltaBytes : 0;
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
    _dirty(region, hard: true);
    return false;
  }

  void _commitUpload(VoxelUpload upload) {
    final region = upload.region;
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
    region.renderedRevision = upload.revision;
    region.node = upload.parts.isEmpty ? null : upload.node;
    if (region.node != null) root.add(region.node!);
    final stillDirty =
        region.revision != upload.revision || region.formatEpoch != upload.formatEpoch || region.step != upload.step;
    region.consecutiveDiscards = stillDirty ? math.max(region.consecutiveDiscards, 1) : 0;
    _setRegionFlags(region, dirty: stillDirty);
  }

  void _drainUploads() {
    _uploads.drain(
      isFailed: () => _failed,
      isValid: _isValidUpload,
      onStale: (upload) => _onStaleDiscard(upload.region, upload.revision, upload.formatEpoch, upload.step),
      admit: _admitUpload,
      residentBytes: () => _residentBytes,
      buildPartNode: _buildPartNode,
      commitRegion: _commitUpload,
      onRetry: _requeueIfNeeded,
    );
  }

  void _dispatchNext() {
    _dispatcher.dispatchNext(
      isStopped: () => _disposed || _failed,
      canDispatch: () => _refreshIn > 0,
      isActiveRegion: _isActiveRegion,
      isRounded: () => shape.cornerRadius > 0,
      onBeforeDispatch: _lod.cancel,
      canAcceptResult: _canAcceptResult,
      onStaleDiscard: _onStaleDiscard,
      isValidUpload: _isValidUpload,
      admitUpload: (upload) => _admitUpload(upload, includePending: true),
      onRetryRegion: _requeueIfNeeded,
      onWorkAvailable: onWorkAvailable,
      onWorkerError: (error) {
        if (_disposed) return;
        _failed = true;
        onError(error);
      },
    );
  }

  /// Disposes the renderer, worker, caches, and all resident GPU buffers.
  void dispose() {
    _disposed = true;
    _coldCache.dispose();
    _lod.dispose();
    _clock.stop();
    worker.dispose();
    _uploads.dispose();
    _queue.clear();
    for (final region in _regions.values) {
      if (region.node != null) {
        root.remove(region.node!);
        geometry.releaseNode(region.node!);
      }
    }
    _regions.clear();
    _dirtyNeededCount = 0;
    geometry.trimBufferPool();
  }
}
