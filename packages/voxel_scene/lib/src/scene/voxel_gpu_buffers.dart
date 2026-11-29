import 'dart:typed_data';

// Narrow version-pinned GPU buffer seam matching VoxelGeometry.bind.
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as scene_gpu;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

/// Creates a quarantined host-visible GPU buffer pool shared across board
/// ([VoxelGpuRecordStore]) and terrain ([VoxelChunkView]) instanced renderers.
QuarantinedBufferPool<scene_gpu.DeviceBuffer> createVoxelGpuBufferPool({
  int quarantineFrames = 4,
  int minBucketBytes = 4096,
  int maxPooledBytes = 32 * 1024 * 1024,
}) => QuarantinedBufferPool<scene_gpu.DeviceBuffer>(
  allocate: (capacityBytes) =>
      scene_gpu.gpuContext.createDeviceBuffer(scene_gpu.StorageMode.hostVisible, capacityBytes),
  onEvict: scene_gpu.gpuHost.releaseBuffer,
  quarantineFrames: quarantineFrames,
  minBucketBytes: minBucketBytes,
  maxPooledBytes: maxPooledBytes,
);

/// Process-lifetime static template vertex and index views shared by every
/// [VoxelGeometry] and [InstancedTerrainGeometry] batch.
final class SharedVoxelTemplates {
  SharedVoxelTemplates._({
    required this.roundedVertices,
    required this.roundedIndices,
    required this.quadVertices,
    required this.quadCornerUint32,
    required this.quadIndices,
  });

  static SharedVoxelTemplates? _cached;

  /// Uploads and caches the shared voxel template buffers on first use.
  static SharedVoxelTemplates resolve() => _cached ??= _upload();

  /// Vertex buffer view for the rounded-box template mesh.
  final scene_gpu.BufferView roundedVertices;

  /// Index buffer view for the rounded-box template mesh.
  final scene_gpu.BufferView roundedIndices;

  /// Float32 corner-code vertex buffer view for unit face quads.
  final scene_gpu.BufferView quadVertices;

  /// Uint32 corner-index vertex buffer view for instanced terrain quads.
  final scene_gpu.BufferView quadCornerUint32;

  /// Index buffer view for unit face quads.
  final scene_gpu.BufferView quadIndices;

  static final _quad = Float32List.fromList([0, 1, 2, 3]);
  static final _quadUint32 = Uint32List.fromList([0, 1, 2, 3]);
  static final _quadIdx = Uint16List.fromList([0, 1, 2, 0, 2, 3]);

  static SharedVoxelTemplates _upload() {
    final roundedVerts = roundedBoxTemplate.vertices;
    final roundedIdx = roundedBoxTemplate.indices;

    final totalVertBytes = roundedVerts.lengthInBytes + _quad.lengthInBytes + _quadUint32.lengthInBytes;
    final totalIdxBytes = roundedIdx.lengthInBytes + _quadIdx.lengthInBytes;
    final buffers = scene_gpu.createGeometryBuffers(totalVertBytes, totalIdxBytes);

    var vOffset = 0;
    scene_gpu.writeGeometryData(buffers.vertex, roundedVerts, destinationOffsetInBytes: vOffset);
    final roundedVertView = scene_gpu.BufferView(
      buffers.vertex,
      offsetInBytes: vOffset,
      lengthInBytes: roundedVerts.lengthInBytes,
    );
    vOffset += roundedVerts.lengthInBytes;

    scene_gpu.writeGeometryData(buffers.vertex, _quad, destinationOffsetInBytes: vOffset);
    final quadVertView = scene_gpu.BufferView(
      buffers.vertex,
      offsetInBytes: vOffset,
      lengthInBytes: _quad.lengthInBytes,
    );
    vOffset += _quad.lengthInBytes;

    scene_gpu.writeGeometryData(buffers.vertex, _quadUint32, destinationOffsetInBytes: vOffset);
    final quadUint32View = scene_gpu.BufferView(
      buffers.vertex,
      offsetInBytes: vOffset,
      lengthInBytes: _quadUint32.lengthInBytes,
    );

    var iOffset = buffers.indexBaseOffset;
    scene_gpu.writeGeometryData(buffers.index, roundedIdx, destinationOffsetInBytes: iOffset);
    final roundedIdxView = scene_gpu.BufferView(
      buffers.index,
      offsetInBytes: iOffset,
      lengthInBytes: roundedIdx.lengthInBytes,
    );
    iOffset += roundedIdx.lengthInBytes;

    scene_gpu.writeGeometryData(buffers.index, _quadIdx, destinationOffsetInBytes: iOffset);
    final quadIdxView = scene_gpu.BufferView(
      buffers.index,
      offsetInBytes: iOffset,
      lengthInBytes: _quadIdx.lengthInBytes,
    );

    if (identical(buffers.vertex, buffers.index)) {
      buffers.vertex.flush(offsetInBytes: 0, lengthInBytes: totalVertBytes + totalIdxBytes);
    } else {
      buffers.vertex.flush(offsetInBytes: 0, lengthInBytes: totalVertBytes);
      buffers.index.flush(offsetInBytes: 0, lengthInBytes: totalIdxBytes);
    }

    return SharedVoxelTemplates._(
      roundedVertices: roundedVertView,
      roundedIndices: roundedIdxView,
      quadVertices: quadVertView,
      quadCornerUint32: quadUint32View,
      quadIndices: quadIdxView,
    );
  }
}

/// Quarantined pool of dynamic per-region instance record buffers.
final class VoxelGpuRecordStore {
  /// Creates a record store backed by [pool] or a default 16 MiB GPU buffer pool.
  VoxelGpuRecordStore({QuarantinedBufferPool<scene_gpu.DeviceBuffer>? pool})
    : _pool = pool ?? createVoxelGpuBufferPool(maxPooledBytes: 16 * 1024 * 1024);

  final QuarantinedBufferPool<scene_gpu.DeviceBuffer> _pool;

  /// Advances the pool frame counter so quarantined buffers can be reused.
  void advanceFrame() => _pool.advanceFrame();

  /// Evicts idle pooled buffers until total ready bytes are at most [maxBytes].
  void trim({int maxBytes = 4 * 1024 * 1024}) => _pool.trimReady(maxBytes: maxBytes);

  /// Uploads [part] instance records and returns the bound vertex/index views
  /// and buffer lease.
  ({
    List<scene_gpu.BufferView> vertexStreams,
    int vertexCount,
    scene_gpu.BufferView indices,
    PooledBufferLease<scene_gpu.DeviceBuffer>? lease,
  })
  uploadPart(VoxelMeshPart part) {
    final templates = SharedVoxelTemplates.resolve();
    final rounded = part.kind == VoxelMeshKind.roundedCubes;
    final templateVertices = rounded ? templates.roundedVertices : templates.quadVertices;
    final vertexCount = rounded ? roundedBoxTemplate.vertices.length ~/ 6 : 4;
    final templateIndices = rounded ? templates.roundedIndices : templates.quadIndices;

    final recordBytes = part.records.lengthInBytes;
    final lease = _pool.acquire(recordBytes > 0 ? recordBytes : 16);
    if (recordBytes > 0) {
      scene_gpu.writeGeometryData(lease.buffer, part.records, destinationOffsetInBytes: 0);
      lease.buffer.flush(offsetInBytes: 0, lengthInBytes: recordBytes);
    }
    final recordView = scene_gpu.BufferView(lease.buffer, offsetInBytes: 0, lengthInBytes: recordBytes);
    return (
      vertexStreams: [templateVertices, recordView],
      vertexCount: vertexCount,
      indices: templateIndices,
      lease: lease,
    );
  }

  /// Returns [lease] to the quarantine pool if non-null.
  void release(PooledBufferLease<scene_gpu.DeviceBuffer>? lease) {
    if (lease != null) _pool.release(lease);
  }
}
