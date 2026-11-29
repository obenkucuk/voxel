import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_scene/scene.dart';
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as scene_gpu;
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';

import '../board/voxel_gpu_buffers.dart';
import 'instanced_terrain_geometry.dart';
import 'terrain_material.dart';

/// Region-batched GPU-instanced [ChunkMeshSink] drawing all terrain passes
/// (solid, cutout, glow, liquid) in 12 bytes per quad via [InstancedTerrainGeometry].
final class VoxelChunkView implements ChunkMeshSink {
  VoxelChunkView({
    String rootName = 'World',
    this.regionChunks = 4,
    QuarantinedBufferPool<scene_gpu.DeviceBuffer>? recordPool,
  }) : assert(regionChunks >= 1, 'A region must contain at least one chunk'),
       assert(
         regionChunks * ChunkSize.sizeX <= 64 && regionChunks * ChunkSize.sizeZ <= 64,
         '12-byte TerrainQuadRecord region span supports up to 64 m horizontally',
       ),
       root = Node(name: rootName),
       _injectedRecordPool = recordPool {
    matSolid = TerrainMaterial()
      ..roughnessFactor = 1.0
      ..metallicFactor = 0.0
      ..specular = 0.0;
    matCutout = TerrainMaterial()
      ..roughnessFactor = 1.0
      ..metallicFactor = 0.0
      ..specular = 0.0
      ..doubleSided = true;
    matLiquid = TerrainMaterial()
      ..roughnessFactor = 0.15
      ..metallicFactor = 0.1
      ..alphaMode = AlphaMode.blend
      ..doubleSided = true;
    // Glow faces render full-bright unlit through the exact same 12B shader path.
    matGlow = UnlitMaterial()..vertexColorWeight = 1.0;
  }

  static const int rebuildBudgetUsec = 2000;

  final Node root;
  final int regionChunks;

  late final TerrainMaterial matSolid;
  late final TerrainMaterial matCutout;
  late final TerrainMaterial matLiquid;
  late final UnlitMaterial matGlow;

  final Map<ChunkPos, TerrainChunkMesh> _chunks = {};
  final Map<ChunkPos, Node> _regions = {};
  final Map<ChunkPos, List<InstancedTerrainGeometry>> _regionGeoms = {};
  final Map<ChunkPos, int> _regionQuads = {};
  final Set<ChunkPos> _dirty = {};
  bool _frameAdvancedExternally = false;

  final QuarantinedBufferPool<scene_gpu.DeviceBuffer>? _injectedRecordPool;
  late final QuarantinedBufferPool<scene_gpu.DeviceBuffer> _recordPool =
      _injectedRecordPool ?? createVoxelGpuBufferPool(maxPooledBytes: 32 * 1024 * 1024);

  int get chunkCount => _chunks.length;
  int get regionCount => _regions.length;
  int get pendingRegions => _dirty.length;
  int get totalQuadCount => _regionQuads.values.fold(0, (a, b) => a + b);
  int get pooledBufferCount => _recordPool.pooledBufferCount;

  /// Advances the GPU buffer quarantine frame fence once per rendered frame.
  void advanceFrame() {
    _frameAdvancedExternally = true;
    _recordPool.advanceFrame();
  }

  void setSkyIntensity(double value) {
    matSolid.skyIntensity = value;
    matCutout.skyIntensity = value;
    matLiquid.skyIntensity = value;
  }

  /// Region coordinate containing chunk [pos] via floor division.
  ChunkPos regionOf(ChunkPos pos) {
    final rx = pos.x < 0 ? -((-pos.x + regionChunks - 1) ~/ regionChunks) : pos.x ~/ regionChunks;
    final rz = pos.z < 0 ? -((-pos.z + regionChunks - 1) ~/ regionChunks) : pos.z ~/ regionChunks;
    return (x: rx, z: rz);
  }

  @override
  void apply(ChunkPos pos, ChunkMeshResult surface) {
    if (surface is! TerrainChunkMesh) {
      throw ArgumentError.value(surface, 'surface', 'VoxelChunkView requires a TerrainChunkMesh');
    }
    _chunks[pos] = surface;
    _dirty.add(regionOf(pos));
  }

  @override
  void remove(ChunkPos pos) {
    if (_chunks.remove(pos) != null) _dirty.add(regionOf(pos));
  }

  /// Merges [parts] into a contiguous 12-byte-per-quad buffer with chunk offsets applied.
  static Uint32List? mergeQuads(List<(ChunkPos offset, Uint32List quads)> parts) {
    var totalWords = 0;
    for (final (_, q) in parts) {
      totalWords += q.length;
    }
    if (totalWords == 0) return null;
    final out = Uint32List(totalWords);
    var dst = 0;
    for (final (offset, src) in parts) {
      final dx = offset.x;
      final dz = offset.z;
      for (var i = 0; i < src.length; i += 3) {
        out[dst] = TerrainQuadRecord.shiftChunkOffset(src[i], dx, dz);
        out[dst + 1] = src[i + 1];
        out[dst + 2] = src[i + 2];
        dst += 3;
      }
    }
    return out;
  }

  /// Rebuilds dirty regions closest to [near] within [budgetUsec].
  void rebuild(ChunkPos near, {int budgetUsec = rebuildBudgetUsec}) {
    if (!_frameAdvancedExternally) {
      _recordPool.advanceFrame();
    }
    _frameAdvancedExternally = false;
    if (_dirty.isEmpty) {
      _recordPool.trimReady();
      return;
    }
    final watch = Stopwatch()..start();
    final centre = regionOf(near);
    int d2(ChunkPos r) => (r.x - centre.x) * (r.x - centre.x) + (r.z - centre.z) * (r.z - centre.z);
    final order = _dirty.toList()..sort((a, b) => d2(a).compareTo(d2(b)));
    var built = 0;
    for (final region in order) {
      final members = _members(region);
      if (members.isNotEmpty) {
        if (built > 0 && watch.elapsedMicroseconds >= budgetUsec) continue;
        _build(region, members);
        built += 1;
      } else {
        _releaseRegion(region);
      }
      _dirty.remove(region);
    }
    _recordPool.trimReady();
  }

  List<(ChunkPos, TerrainChunkMesh)> _members(ChunkPos region) => [
    for (var dx = 0; dx < regionChunks; dx++)
      for (var dz = 0; dz < regionChunks; dz++)
        if (_chunks[(x: region.x * regionChunks + dx, z: region.z * regionChunks + dz)] case final c?)
          ((x: dx, z: dz), c),
  ];

  void _releaseRegion(ChunkPos region) {
    final oldNode = _regions.remove(region);
    if (oldNode != null) root.remove(oldNode);
    _regionQuads.remove(region);
    final oldGeoms = _regionGeoms.remove(region);
    if (oldGeoms != null) {
      for (final g in oldGeoms) {
        g.releaseBuffer();
      }
    }
  }

  void _build(ChunkPos region, List<(ChunkPos, TerrainChunkMesh)> members) {
    _releaseRegion(region);
    final node = Node(name: 'region_${region.x}_${region.z}')
      ..position = Vector3(
        region.x * regionChunks * ChunkSize.sizeX.toDouble(),
        0,
        region.z * regionChunks * ChunkSize.sizeZ.toDouble(),
      );

    var minY = double.infinity;
    var maxY = double.negativeInfinity;
    for (final (_, c) in members) {
      if (c.faces == 0) continue;
      minY = math.min(minY, c.minY);
      maxY = math.max(maxY, c.maxY);
    }
    final bounds = minY.isFinite
        ? Aabb3.minMax(
            Vector3(0, minY, 0),
            Vector3(regionChunks * ChunkSize.sizeX.toDouble(), maxY, regionChunks * ChunkSize.sizeZ.toDouble()),
          )
        : Aabb3.minMax(
            Vector3.zero(),
            Vector3(regionChunks * ChunkSize.sizeX.toDouble(), 0, regionChunks * ChunkSize.sizeZ.toDouble()),
          );

    final geoms = <InstancedTerrainGeometry>[];
    var regionQuadTotal = 0;

    void addLayer(Uint32List Function(TerrainChunkMesh) select, Material material, {bool shadowStatic = true}) {
      final merged = mergeQuads([
        for (final (offset, c) in members)
          if (select(c).isNotEmpty) (offset, select(c)),
      ]);
      if (merged == null) return;
      regionQuadTotal += merged.length ~/ 3;
      if (TerrainMaterial.loaded) {
        final geom = InstancedTerrainGeometry(merged, bounds, pool: _recordPool);
        geoms.add(geom);
        final child = Node(mesh: Mesh(geom, material));
        if (shadowStatic) child.shadowStatic = true;
        node.add(child);
      } else {
        node.add(Node());
      }
    }

    addLayer((c) => c.solidQuads, matSolid);
    addLayer((c) => c.cutoutQuads, matCutout);
    addLayer((c) => c.glowQuads, matGlow);
    addLayer((c) => c.liquidQuads, matLiquid, shadowStatic: false);

    if (geoms.isNotEmpty) {
      _regionGeoms[region] = geoms;
    }
    _regionQuads[region] = regionQuadTotal;
    root.add(node);
    _regions[region] = node;
  }

  /// Releases all region GPU buffers and disposes the buffer pool.
  void dispose() {
    for (final region in _regions.keys.toList()) {
      _releaseRegion(region);
    }
    _chunks.clear();
    _dirty.clear();
    _recordPool.dispose();
  }
}
