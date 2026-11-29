part of 'voxel_renderer.dart';

extension _VoxelRendererUploads on VoxelRenderer {
  bool get _lodSettled => !_busy && _uploads.isEmpty && _queue.isEmpty;

  // Refining by one step can multiply geometry substantially. Require ample
  // headroom and a quiet period; a failed probe still uses the normal budget
  // check and retains every needed resident mesh.
  bool get _canRecoverLod =>
      _forcedDetailStep == null && _lodBias > 0 && _lodSettled && _residentBytes < VoxelRenderer.meshBudgetBytes ~/ 8;

  void _cancelLodRecovery() {
    _lodRecovery?.cancel();
    _lodRecovery = null;
    _lodRecoveryReady = false;
  }

  void _updateLodRecovery() {
    if (!_lodSettled) {
      _cancelLodRecovery();
      return;
    }
    _recoveringLod = false;
    if (_lodRecoveryBlocked) {
      final previous = _lodRecoveryBlockedBytes;
      if (previous == null) {
        _lodRecoveryBlockedBytes = _residentBytes;
      } else if (_residentBytes < previous ~/ 2) {
        _lodRecoveryBlocked = false;
        _lodRecoveryBlockedBytes = null;
      }
    }
    if (!_canRecoverLod || _lodRecoveryBlocked) {
      _cancelLodRecovery();
      return;
    }
    // A timer wakes an idle scene once, instead of keeping frame rendering
    // alive solely to count down the recovery delay.
    _lodRecovery ??= Timer(VoxelRenderer._lodRecoveryDelay, () {
      _lodRecovery = null;
      if (_disposed) return;
      _lodRecoveryReady = true;
      _refreshIn = 0;
      onWorkAvailable();
    });
  }

  // Resident memory is checked immediately before staging each result, so
  // queued results cannot independently reserve the same free GPU capacity.
  bool _admitUpload(_Upload upload, {bool includePending = false}) {
    final region = upload.region;
    final pendingDelta = includePending ? _uploads.fold<int>(0, (n, ready) => n + ready.bytes - ready.region.bytes) : 0;
    _trimCold(extraBytes: pendingDelta + upload.bytes - region.bytes);
    if (_residentBytes + pendingDelta - region.bytes + upload.bytes <= VoxelRenderer.meshBudgetBytes) {
      return true;
    }
    if (_forcedDetailStep != null || upload.step == _maxDetailStep) {
      _failed = true;
      onError(StateError('Required geometry exceeds mesh cache budget.'));
      return false;
    }
    _lodBias = math.min(5, _lodBias + 1);
    if (_recoveringLod) {
      _lodRecoveryBlocked = true;
      _lodRecoveryBlockedBytes = null;
      _recoveringLod = false;
    }
    _cancelLodRecovery();
    _refreshIn = 0;
    _dirty(region);
    return false;
  }

  void _removeUpload(_Upload upload, {bool retry = false}) {
    _uploads.remove(upload);
    if (!identical(upload.region.node, upload.node)) {
      geometry.releaseNode(upload.node);
    }
    _pendingUploadBytes -= upload.bytes;
    _uploadBackpressured = false;
    upload.region.inFlight = false;
    upload.region.inFlightStep = 0;
    if (retry && identical(_regions[upload.region.key], upload.region) && upload.region.needed) {
      _queue.put(upload.region);
    }
  }

  void _pruneUploads() {
    if (_uploads.isEmpty) return;
    List<_Upload>? stale;
    for (final upload in _uploads) {
      if (!identical(_regions[upload.region.key], upload.region) ||
          upload.region.revision != upload.revision ||
          !upload.region.needed) {
        (stale ??= <_Upload>[]).add(upload);
      }
    }
    if (stale == null) return;
    for (final upload in stale) {
      _removeUpload(upload, retry: true);
    }
  }

  void _uploadMeshes() {
    if (_uploads.isEmpty) return;
    // One shared budget for the entire frame, not one allowance per region.
    final watch = Stopwatch()..start();
    var uploadedThisSlice = 0;
    try {
      while (_uploads.isNotEmpty && !_failed) {
        final upload = _uploads.first;
        final region = upload.region;
        if (!identical(_regions[region.key], region) || region.revision != upload.revision || !region.needed) {
          _removeUpload(upload, retry: true);
          continue;
        }
        final now = preparationNowMicros();
        if (!upload.started) {
          if (!_admitUpload(upload)) {
            _removeUpload(upload, retry: true);
            // Re-evaluate every queued LOD after pressure changed the bias.
            return;
          }
          _profileUploadWaitMicros += now - upload.queuedAt;
          upload.started = true;
        } else {
          _profileUploadSliceWaitMicros += now - upload.lastYield;
          if (upload.nextPart == upload.parts.length) {
            _profileEmptyCompletions++;
          }
        }
        _profileUploadSlices++;
        while (upload.nextPart < upload.parts.length) {
          final part = upload.parts[upload.nextPart];
          if (uploadedThisSlice > 0 &&
              _uploadUsPerByte != null &&
              watch.elapsedMicroseconds + part.gpuBytes * _uploadUsPerByte! > VoxelRenderer.uploadBudgetMicros) {
            upload.lastYield = preparationNowMicros();
            return;
          }
          upload.nextPart++;
          final partStart = watch.elapsedMicroseconds;
          final meshGeometry = geometry.create(part, optimized: _optimizedJoints, radius: shape.cornerRadius);
          final castsShadow =
              part.kind != VoxelMeshKind.backingFaces && part.kind != VoxelMeshKind.backingCaps;
          upload.node.add(
            Node(mesh: _createPartMesh(meshGeometry))
              ..shadowStatic = true
              ..shadowCastingMode = castsShadow ? ShadowCastingMode.on : ShadowCastingMode.off,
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
          if (watch.elapsedMicroseconds >= VoxelRenderer.uploadBudgetMicros && upload.nextPart < upload.parts.length) {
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
        _profileLastCommitMicros = preparationNowMicros();
        if (watch.elapsedMicroseconds >= VoxelRenderer.uploadBudgetMicros) {
          return;
        }
      }
    } finally {
      _profileUploadCpuMicros += voxelPreparationProfiling ? watch.elapsedMicroseconds : 0;
    }
  }

  void _release(_Region region) {
    _cold.remove(region.key);
    if (_smallCold.remove(region.key) != null) {
      _smallColdBytes -= region.bytes;
    }
    if (region.node != null) {
      root.remove(region.node!);
      geometry.releaseNode(region.node!);
    }
    _residentBytes -= region.bytes;
    region.node = null;
    region.bytes = region.faces = region.triangles = region.renderedStep = 0;
    region.dirty = true;
  }

  void _trimCold({int extraBytes = 0}) {
    final now = _clock.elapsedMicroseconds / 1e6;
    while (_smallColdBytes > VoxelRenderer._smallCacheBytes || _smallCold.length > VoxelRenderer._smallCacheRegions) {
      _release(_smallCold.values.first);
      _evictions++;
    }
    while (_residentBytes + extraBytes > VoxelRenderer.meshBudgetBytes && (_cold.isNotEmpty || _smallCold.isNotEmpty)) {
      final oldest = _cold.isEmpty
          ? _smallCold.values.first
          : _smallCold.isEmpty
          ? _cold.values.first
          : _cold.values.first.lastNeeded <= _smallCold.values.first.lastNeeded
          ? _cold.values.first
          : _smallCold.values.first;
      _release(oldest);
      _evictions++;
    }
    while (_cold.isNotEmpty) {
      final region = _cold.values.first;
      if (now - region.lastNeeded < VoxelRenderer._coldGraceSeconds &&
          _residentBytes + extraBytes <= VoxelRenderer.meshBudgetBytes) {
        break;
      }
      _release(region);
      _evictions++;
    }
    _expiry?.cancel();
    _expiry = null;
    if (_cold.isNotEmpty) {
      final remaining = VoxelRenderer._coldGraceSeconds - (now - _cold.values.first.lastNeeded);
      _expiry = Timer(Duration(microseconds: math.max(1, (remaining * 1e6).ceil())), () {
        if (_disposed) return;
        _trimCold();
        onWorkAvailable();
      });
    }
  }
}
