import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:ui' show Color, Size;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/worker.dart';
import 'voxel_geometry.dart';

part 'voxel_region_heap.dart';
part 'voxel_renderer_uploads.dart';

/// Retained scene nodes keep Flutter rebuilds independent of world size.
/// Storage chunks (16³), mesh regions (32³), and LOD are separate decisions.
class VoxelRenderer {
  final int _profileStart = preparationNowMicros();
  int _profileRegionSyncMicros = 0, _profileJobSetupMicros = 0;
  int _profileJobWallMicros = 0, _profileUploadWaitMicros = 0;
  int _profileUploadSliceWaitMicros = 0, _profileUploadCpuMicros = 0;
  int _profileDispatches = 0, _profileUploadSlices = 0, _profileEmptyCompletions = 0;
  int _profileLastCommitMicros = 0;
  VoxelRenderer({
    required this.model,
    required this.worker,
    this.parallelPreparation = false,
    required this.onError,
    required this.geometry,
    required this.material,
    this.referenceMaterial,
    required this.onWorkAvailable,
    this.renderColors = const {},
    this._shape = const VoxelBlockShape(),
    this._roundingShading = false,
    this.editCoalesceInterval = Duration.zero,
  }) {
    _updateMaterialParams();
    _positionRoot();
    final regionStart = preparationNowMicros();
    _syncRegions();
    _profileRegionSyncMicros = preparationNowMicros() - regionStart;
    _preparing = parallelPreparation && _regions.length >= 16;
    _peakMeshConcurrency = _preparing ? 2 : 1;
  }

  static const highMeshBudgetBytes = 64 * 1024 * 1024;
  static const lowMeshBudgetBytes = 32 * 1024 * 1024;

  /// Platform-aware resident mesh memory ceiling (32 MiB on Web, 64 MiB on native).
  static int get meshBudgetBytes => kIsWeb ? lowMeshBudgetBytes : highMeshBudgetBytes;
  static const maxReadyMeshes = 4;
  static const maxPreparationMeshes = 16;
  static const readyMeshBudgetBytes = 8 * 1024 * 1024;
  static const uploadBudgetMicros = 2500;
  static const _coldGraceSeconds = 2.0;
  static const _smallMeshBytes = 4096;
  static const _smallCacheBytes = 256 * 1024;
  static const _smallCacheRegions = 64;
  static const _lodRecoveryDelay = Duration(seconds: 5);
  final VoxelModel model;
  final VoxelGeometry geometry;
  final Map<int, int> renderColors;
  final VoxelWorker worker;
  final bool parallelPreparation;
  final Duration editCoalesceInterval;
  bool _preparing = false;
  int _peakMeshConcurrency = 1;
  int get _meshConcurrency => _preparing ? 2 : 1;
  final void Function(Object error) onError;
  final void Function() onWorkAvailable;
  final root = Node();
  final PreprocessedMaterial material;
  final PreprocessedMaterial? referenceMaterial;
  bool _optimizedJoints = false;
  PreprocessedMaterial get _activeMaterial => _optimizedJoints || referenceMaterial == null ? material : referenceMaterial!;
  final Map<ChunkKey, _Region> _regions = {};
  final _queue = _RegionHeap();
  // Only unneeded resident meshes are in this LRU. Active receivers/casters
  // cannot be evicted to make room for an unrelated background region.
  final LinkedHashMap<ChunkKey, _Region> _cold = LinkedHashMap();
  final LinkedHashMap<ChunkKey, _Region> _smallCold = LinkedHashMap();
  int _smallColdBytes = 0;
  final _clock = Stopwatch()..start();
  Timer? _expiry;
  Timer? _lodRecovery;
  bool _lodRecoveryReady = false, _recoveringLod = false;
  bool _lodRecoveryBlocked = false;
  int? _lodRecoveryBlockedBytes;
  VoxelBlockShape _shape;
  VoxelBlockShape get shape => _shape;
  bool _roundingShading;
  bool get roundingShading => _roundingShading;

  void setRoundingShading(bool value) {
    if (_roundingShading == value) return;
    _roundingShading = value;
    _updateMaterialParams();
    onWorkAvailable();
  }

  int get _maxDetailStep => shape.cornerRadius > 0 || shape.hasBacking ? 16 : 32;
  int _residentBytes = 0;
  int _lodBias = 0;
  int _evictions = 0, _discardedJobs = 0, _peakMeshBytes = 0;
  int? _forcedDetailStep;
  bool _visibilityEnabled = true;
  bool _jointShadingEnabled = true;
  double _refreshIn = 0;
  int _inFlightJobs = 0;
  bool get _busy => _inFlightJobs > 0;
  bool _disposed = false, _failed = false;
  final _uploads = ListQueue<_Upload>();
  int _pendingUploadBytes = 0, _peakPendingUploadBytes = 0;
  int _peakReadyMeshes = 0, _backpressureDrops = 0;
  bool _uploadBackpressured = false;
  double? _uploadUsPerByte;
  vm.Vector3? _lastEye, _lastForward;
  bool? _lastOrthographic;
  double? _lastOrthoPixelScale, _lastOrthoScaleX;
  double? _lastOrthoOffsetX, _lastOrthoOffsetY;
  double? _lastOrthoDepthScale, _lastOrthoDepthOffset;

  int get _readyMeshLimit => _preparing ? maxPreparationMeshes : maxReadyMeshes;

  static const _supportedDetailSteps = [1, 2, 4, 8, 16, 32];

  int get regionCount => _regions.length;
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
    var coldBytes = _smallColdBytes;
    for (final region in _cold.values) {
      coldBytes += region.bytes;
    }
    return {
      'preparationProfiling': voxelPreparationProfiling,
      'preparationRegionSyncCpuMs': _profileRegionSyncMicros / 1000,
      'preparationJobBuildCpuMs': _profileJobSetupMicros / 1000,
      'preparationWorkerRoundTripMs': _profileJobWallMicros / 1000,
      'preparationUploadQueueWaitMs': _profileUploadWaitMicros / 1000,
      'preparationUploadSliceWaitMs': _profileUploadSliceWaitMicros / 1000,
      'preparationGeometrySetupCpuMs': _profileUploadCpuMicros / 1000,
      'preparationDispatches': _profileDispatches,
      'preparationUploadSlices': _profileUploadSlices,
      'preparationEmptyCompletionSlices': _profileEmptyCompletions,
      'preparationLastMeshResidentMs': _profileLastCommitMicros == 0
          ? 0
          : (_profileLastCommitMicros - _profileStart) / 1000,
      'regions': _regions.length,
      'visibilityEnabled': _visibilityEnabled,
      'jointAlgorithm': _optimizedJoints ? 'optimized' : 'reference',
      'jointCoreFraction': _activeMaterial.parameters.getFloat('core_fraction'),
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
      'coldCacheRegions': _cold.length + _smallCold.length,
      'smallMeshCacheRegions': _smallCold.length,
      'smallMeshCacheBytesEstimate': _smallColdBytes,
      'coldCacheBytesEstimate': coldBytes,
      'meshEvictions': _evictions,
      'discardedMeshJobs': _discardedJobs,
      'pendingUploadBytesEstimate': _pendingUploadBytes,
      'peakPendingUploadBytesEstimate': _peakPendingUploadBytes,
      'readyMeshResults': _uploads.length,
      'readyMeshLimit': _readyMeshLimit,
      'peakReadyMeshResults': _peakReadyMeshes,
      'meshBackpressureDrops': _backpressureDrops,
      'dirtyRegions': dirtyRegions,
      'dirtyNeededRegions': dirtyNeededRegions,
      'lodBias': _lodBias,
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
    final region = _regions[(x: cell.x ~/ voxelRegionSize, y: cell.y ~/ voxelRegionSize, z: cell.z ~/ voxelRegionSize)];
    return region == null || !region.needed || !region.dirty;
  }

  void _positionRoot() {
    root.scale = vm.Vector3.all(shape.pitch);
    root.position = vm.Vector3(-shape.extent(model.width) / 2, 0, -shape.extent(model.depth) / 2);
    for (final region in _regions.values) {
      _updateBounds(region);
    }
  }

  _Region _createRegion(ChunkKey key) {
    final region = _Region(key);
    _updateBounds(region);
    return region;
  }

  void _updateBounds(_Region region) {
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
    final wanted = <ChunkKey>{};
    for (final key in model.chunkKeys) {
      final x = key.x >> 1, y = key.y >> 1, z = key.z >> 1;
      // Partial junctions may have support only in positive neighbors. Their
      // lower owning region must exist even when it has no occupied cube.
      for (var ry = shape.hasBacking && key.y.isEven ? y - 1 : y; ry <= y; ry++) {
        for (var rz = shape.hasBacking && key.z.isEven ? z - 1 : z; rz <= z; rz++) {
          for (var rx = shape.hasBacking && key.x.isEven ? x - 1 : x; rx <= x; rx++) {
            if (rx >= 0 && ry >= 0 && rz >= 0) {
              wanted.add((x: rx, y: ry, z: rz));
            }
          }
        }
      }
    }
    for (final key in _regions.keys.toList()) {
      if (wanted.contains(key)) continue;
      final region = _regions.remove(key)!;
      _queue.remove(region);
      _release(region);
    }
    for (final key in wanted) {
      _regions.putIfAbsent(key, () => _createRegion(key));
    }
    _refreshIn = 0;
  }

  bool _regionNeeded(ChunkKey key) {
    if (key.x < 0 || key.y < 0 || key.z < 0) return false;
    final n = shape.hasBacking ? 3 : 2;
    for (var dy = 0; dy < n; dy++) {
      for (var dz = 0; dz < n; dz++) {
        for (var dx = 0; dx < n; dx++) {
          if (model.hasChunk((x: key.x * 2 + dx, y: key.y * 2 + dy, z: key.z * 2 + dz))) {
            return true;
          }
        }
      }
    }
    return false;
  }

  void invalidate(VoxelChange change) {
    if (_disposed) return;
    // An edit can remove the expensive geometry that caused a failed probe.
    // Camera motion alone deliberately does not clear this latch.
    _lodRecoveryBlocked = false;
    _lodRecoveryBlockedBytes = null;
    _cancelLodRecovery();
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
        if (_regionNeeded(key)) {
          final region = _regions[key];
          if (region == null) {
            // Keep discovery conservative: a new region may need a wider
            // coarse halo when the next visibility/LOD refresh runs.
            _dirty(_regions[key] = _createRegion(key));
          } else if (invalidation.affects(
            key,
            step: _invalidationStep(region),
            rounded: shape.cornerRadius > 0,
            backing: shape.hasBacking,
          )) {
            _dirty(region);
          }
        } else {
          final removed = _regions.remove(key);
          if (removed != null) {
            _queue.remove(removed);
            _release(removed);
          }
        }
      }
      _refreshIn = 0;
    }
  }

  int _invalidationStep(_Region region) {
    var step = math.max(region.step, math.max(region.renderedStep, region.inFlightStep));
    for (final upload in _uploads) {
      if (identical(upload.region, region)) step = math.max(step, upload.step);
    }
    return step;
  }

  /// Update positive radius through uniforms. Crossing radius zero or toggling
  /// backing changes topology and expires stale worker jobs and staged uploads
  /// through the region revision.
  void setShape(VoxelBlockShape value) {
    if (_shape == value) {
      return;
    }
    final topologyChanged =
        (_shape.cornerRadius > 0) != (value.cornerRadius > 0) ||
        _shape.seamBackingEnabled != value.seamBackingEnabled;
    _shape = value;
    if (topologyChanged) {
      _lodRecoveryBlocked = false;
      _lodRecoveryBlockedBytes = null;
      _cancelLodRecovery();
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

  void _dirty(_Region region) {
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
    for (final value in [material, ?referenceMaterial]) {
      value.parameters
        ..setFloat('rounded_surface', roundingShading ? 1 : 0)
        ..setFloat('core_fraction', _jointShadingEnabled ? 1 / shape.pitch : 1)
        ..setColor('filler_color', const Color(voxelFillerColor));
    }
  }

  /// Swap paired vertex/material programs while retaining all geometry buffers.
  /// The candidate is loaded only outside release for numerical A/B runs.
  void setJointAlgorithm(bool optimized) {
    if (_optimizedJoints == optimized) return;
    if (optimized && identical(material, referenceMaterial)) {
      throw StateError('Candidate shader is unavailable in release.');
    }
    if (!optimized && referenceMaterial == null) {
      throw StateError('Reference shader is unavailable in release.');
    }
    _optimizedJoints = optimized;
    void update(Node node) {
      for (final child in node.children) {
        final mesh = child.mesh;
        if (mesh == null) continue;
        final meshGeometry = mesh.primitives.single.geometry;
        geometry.selectVertexShader(meshGeometry, optimized: optimized);
        child.mesh = _createPartMesh(meshGeometry);
      }
    }

    for (final region in _regions.values) {
      if (region.node != null) update(region.node!);
    }
    for (final upload in _uploads) {
      update(upload.node);
    }
    onWorkAvailable();
  }

  Mesh _createPartMesh(Geometry meshGeometry) {
    final mesh = Mesh(meshGeometry, _activeMaterial);
    mesh.primitives.single.drawSelector = geometry.drawSelectorFor(meshGeometry);
    return mesh;
  }

  void tick(Camera camera, Size viewport, double dt, vm.Vector3 lightTravel) {
    if (_disposed || _failed) return;
    geometry.advanceFrame();
    if (_lodRecoveryReady) {
      _lodRecoveryReady = false;
      if (_canRecoverLod && !_lodRecoveryBlocked) {
        _lodBias--;
        _recoveringLod = true;
        _refreshIn = 0;
      }
    }
    _refreshIn -= dt;
    final eye = camera.position, forward = camera.forward;
    final projection = camera.projection;
    final matrix = projection.getProjectionMatrixForViewport(viewport).storage;
    final orthographic = matrix[15].abs() > .5;
    final orthoPixelScale = viewport.height * matrix[5].abs() * .5;
    // Read the projection once per frame, including custom viewport wrappers.
    // A parallel lens change affects culling/LOD even when the eye stays still.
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
      final visibility = _visibilityEnabled ? VoxelFrustum(camera.getFrustum(viewport), lightTravel) : null;
      final light = lightTravel.normalized();
      final pitch = shape.pitch;
      final regionRadius = 16 * math.sqrt(3) * pitch;
      final pixelScale = orthographic
          ? orthoPixelScale
          : projection is PerspectiveProjection
          ? viewport.height / (2 * math.tan(projection.fovRadiansY / 2))
          : viewport.height;
      for (final region in _regions.values) {
        final dx = region.center.x - eye.x;
        final dy = region.center.y - eye.y;
        final dz = region.center.z - eye.z;
        final deltaLength = math.sqrt(dx * dx + dy * dy + dz * dz);
        final distance = math.max(1.0, deltaLength - regionRadius);
        // Clip the last region to the board. Pitch includes a conservative
        // possible joint at its positive boundary, including inter-region joints.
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
          _cold.remove(region.key);
          if (_smallCold.remove(region.key) != null) {
            _smallColdBytes -= region.bytes;
          }
        } else if (region.node != null && !_cold.containsKey(region.key) && !_smallCold.containsKey(region.key)) {
          region.lastNeeded = _clock.elapsedMicroseconds / 1e6;
          if (region.bytes < _smallMeshBytes) {
            _smallCold[region.key] = region;
            _smallColdBytes += region.bytes;
          } else {
            _cold[region.key] = region;
          }
        }
        region.needed = needed;
        if (!needed) continue;
        final pixels = pixelScale / (orthographic ? 1 : distance) / (1 << _lodBias);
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
        // Near and forward regions become available first.
        region.priority = distance + (region.visible ? 0 : 1e7);
        if (region.renderedStep > 0 && region.step > region.renderedStep) {
          // Release expensive old detail before asking for more near detail.
          region.priority -= 1e8;
        }
      }
      _queue.rebuild(_regions.values.where((r) => r.needed && r.dirty && !r.inFlight));
      _trimCold();
    }
    _uploadMeshes();
    _dispatchNext();
    if (isIdle) _preparing = false;
    _updateLodRecovery();
  }

  // Keep the bounded initial workers fed independently of frame installation.
  // A fresh camera/LOD pass is required after edits or memory-pressure changes.
  void _dispatchNext() {
    List<_Region>? deferred;
    try {
      while (true) {
        if (_disposed ||
            _failed ||
            _inFlightJobs >= _meshConcurrency ||
            _uploadBackpressured ||
            _refreshIn <= 0 ||
            _uploads.length + _inFlightJobs >= _readyMeshLimit ||
            _pendingUploadBytes >= readyMeshBudgetBytes) {
          return;
        }
        final nowMicros = _clock.elapsedMicroseconds;
        _Region? candidate;
        while ((candidate = _queue.pop()) != null) {
          final region = candidate!;
          if (!identical(_regions[region.key], region) || !region.dirty || !region.needed) {
            continue;
          }
          final coalesceMicros = editCoalesceInterval.inMicroseconds;
          if (coalesceMicros > 0 &&
              !_preparing &&
              region.renderedStep > 0 &&
              region.step == region.renderedStep &&
              region.lastDispatchedMicros > 0 &&
              nowMicros - region.lastDispatchedMicros < coalesceMicros) {
            (deferred ??= <_Region>[]).add(region);
            continue;
          }
          break;
        }
        final region = candidate;
        if (region == null) return;
        _cancelLodRecovery();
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
        seamBackingEnabled: shape.seamBackingEnabled,
      );
      _profileJobSetupMicros += preparationNowMicros() - setupStart;
      _profileDispatches++;
      final roundTripStart = preparationNowMicros();
      unawaited(
        worker
            .mesh(job)
            .then<void>(
              (parts) {
                _profileJobWallMicros += preparationNowMicros() - roundTripStart;
                _inFlightJobs--;
                if (_disposed || _failed) {
                  region.inFlight = false;
                  region.inFlightStep = 0;
                  return;
                }
                if (!identical(_regions[region.key], region) || region.revision != revision || !region.needed) {
                  region.inFlight = false;
                  region.inFlightStep = 0;
                  _discardedJobs++;
                  if (identical(_regions[region.key], region) && region.needed) {
                    _queue.put(region);
                  }
                  _dispatchNext();
                  onWorkAvailable();
                  return;
                }
                final bytes = parts.fold<int>(0, (sum, part) => sum + part.gpuBytes);
                final upload = _Upload(region, revision, step, parts, bytes, preparationNowMicros());
                _pruneUploads();
                if (!_admitUpload(upload, includePending: true)) {
                  region.inFlight = false;
                  region.inFlightStep = 0;
                  _queue.put(region);
                  onWorkAvailable();
                  return;
                }
                // One large region can proceed alone. Otherwise keep ready
                // records within the byte cap; never accumulate an unbounded tail.
                if (_uploads.isNotEmpty && _pendingUploadBytes + bytes > readyMeshBudgetBytes) {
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
          if (identical(_regions[region.key], region) && region.dirty && region.needed && !region.inFlight) {
            _queue.put(region);
          }
        }
      }
    }
  }

  void dispose() {
    _disposed = true;
    _expiry?.cancel();
    _cancelLodRecovery();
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
    _cold.clear();
    _smallCold.clear();
    _smallColdBytes = 0;
    geometry.trimBufferPool();
  }
}
