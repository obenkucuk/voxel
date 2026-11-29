import 'dart:typed_data';

// Narrow version-pinned GPU buffer seam matching VoxelGeometry.bind.
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as scene_gpu;
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

/// Process-lifetime static template vertex and index views shared by every
/// [VoxelGeometry] and [InstancedTerrainGeometry] batch.
final class SharedVoxelTemplates {
  SharedVoxelTemplates._({
    required this.roundedVertices,
    required this.roundedIndices,
    required this.quadVertices,
    required this.quadCornerUint32,
    required this.quadIndices,
    required this.triangleIndices,
  });

  static SharedVoxelTemplates? _cached;

  static SharedVoxelTemplates resolve() => _cached ??= _upload();

  final scene_gpu.BufferView roundedVertices;
  final scene_gpu.BufferView roundedIndices;
  final scene_gpu.BufferView quadVertices;
  final scene_gpu.BufferView quadCornerUint32;
  final scene_gpu.BufferView quadIndices;
  final scene_gpu.BufferView triangleIndices;

  static final _quad = Float32List.fromList([0, 1, 2, 3]);
  static final _quadUint32 = Uint32List.fromList([0, 1, 2, 3]);
  static final _quadIdx = Uint16List.fromList([0, 1, 2, 0, 2, 3]);
  static final _triIdx = Uint16List.fromList([0, 1, 2]);

  static SharedVoxelTemplates _upload() {
    final roundedVerts = roundedBoxTemplate.vertices;
    final roundedIdx = roundedBoxTemplate.indices;

    final totalVertBytes = roundedVerts.lengthInBytes + _quad.lengthInBytes + _quadUint32.lengthInBytes;
    final totalIdxBytes = roundedIdx.lengthInBytes + _quadIdx.lengthInBytes + _triIdx.lengthInBytes;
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
    iOffset += _quadIdx.lengthInBytes;

    scene_gpu.writeGeometryData(buffers.index, _triIdx, destinationOffsetInBytes: iOffset);
    final triIdxView = scene_gpu.BufferView(
      buffers.index,
      offsetInBytes: iOffset,
      lengthInBytes: _triIdx.lengthInBytes,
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
      triangleIndices: triIdxView,
    );
  }
}

/// Quarantined pool of dynamic per-region instance record buffers.
final class VoxelGpuRecordStore {
  final QuarantinedBufferPool<scene_gpu.DeviceBuffer> _pool = QuarantinedBufferPool<scene_gpu.DeviceBuffer>(
    allocate: (capacityBytes) => scene_gpu.gpuContext.createDeviceBuffer(scene_gpu.StorageMode.hostVisible, capacityBytes),
    onEvict: scene_gpu.gpuHost.releaseBuffer,
    quarantineFrames: 4,
    minBucketBytes: 4096,
    maxPooledBytes: 16 * 1024 * 1024,
  );

  void advanceFrame() => _pool.advanceFrame();

  void trim({int maxBytes = 4 * 1024 * 1024}) => _pool.trimReady(maxBytes: maxBytes);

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
    final templateIndices = switch (part.kind) {
      VoxelMeshKind.roundedCubes => templates.roundedIndices,
      VoxelMeshKind.backingCaps => templates.triangleIndices,
      _ => templates.quadIndices,
    };

    final recordBytes = part.records.lengthInBytes;
    final lease = _pool.acquire(recordBytes > 0 ? recordBytes : 16);
    if (recordBytes > 0) {
      scene_gpu.writeGeometryData(lease.buffer, part.records, destinationOffsetInBytes: 0);
      lease.buffer.flush(offsetInBytes: 0, lengthInBytes: recordBytes);
    }
    final recordView = scene_gpu.BufferView(
      lease.buffer,
      offsetInBytes: 0,
      lengthInBytes: recordBytes,
    );
    return (
      vertexStreams: [templateVertices, recordView],
      vertexCount: vertexCount,
      indices: templateIndices,
      lease: lease,
    );
  }

  void release(PooledBufferLease<scene_gpu.DeviceBuffer>? lease) {
    if (lease != null) _pool.release(lease);
  }
}
