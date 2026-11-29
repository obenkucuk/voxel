import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_scene/scene.dart';
// ignore: implementation_imports
import 'package:flutter_scene/src/gpu/gpu.dart' as scene_gpu;
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

import '../scene/voxel_gpu_buffers.dart';
import 'instanced_terrain_geometry.dart';
import 'terrain_material.dart';

final class _ShiftedChunk {
  _ShiftedChunk({
    required this.solid,
    required this.cutout,
    required this.glow,
    required this.liquid,
    required this.sectionVisibility,
    required this.minY,
    required this.maxY,
    required this.faces,
  });

  final Uint32List solid;
  final Uint32List cutout;
  final Uint32List glow;
  final Uint32List liquid;
  final Uint16List sectionVisibility;
  final double minY;
  final double maxY;
  final int faces;

  Uint32List layer(int index) => switch (index) {
    0 => solid,
    1 => cutout,
    2 => glow,
    _ => liquid,
  };
}

final class _RegionSlot {
  _RegionSlot(this.node);

  final Node node;
  final List<Node?> layerNodes = List<Node?>.filled(4, null);
  final List<InstancedTerrainGeometry?> layerGeoms = List<InstancedTerrainGeometry?>.filled(4, null);
  final Int32List layerQuads = Int32List(4);

  int get totalQuads => layerQuads[0] + layerQuads[1] + layerQuads[2] + layerQuads[3];
}

/// Region-batched GPU-instanced [ChunkMeshSink] drawing all terrain passes
/// (solid, cutout, glow, liquid) in 12 bytes per quad via [InstancedTerrainGeometry].
final class VoxelChunkView implements ChunkMeshSink {
  /// Creates a region-batched terrain chunk view with optional [rootName],
  /// [regionChunks], and [recordPool].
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
       _recordPool = recordPool ?? createVoxelGpuBufferPool(maxPooledBytes: 32 * 1024 * 1024),
       matSolid = TerrainMaterial()
         ..roughnessFactor = 1.0
         ..metallicFactor = 0.0
         ..specular = 0.0,
       matCutout = TerrainMaterial()
         ..roughnessFactor = 1.0
         ..metallicFactor = 0.0
         ..specular = 0.0
         ..doubleSided = true,
       matLiquid = TerrainMaterial()
         ..roughnessFactor = 0.15
         ..metallicFactor = 0.1
         ..alphaMode = AlphaMode.blend
         ..doubleSided = true,
       // Glow faces render full-bright unlit through the exact same 12B shader path.
       matGlow = UnlitMaterial()..vertexColorWeight = 1.0;

  /// Default per-frame CPU budget for rebuilding dirty regions, in microseconds.
  static const int rebuildBudgetUsec = 2000;
  static const int _allLayersMask = 0xF;

  /// Root scene graph node containing all active terrain region nodes.
  final Node root;

  /// Number of chunks along each horizontal axis of a render region.
  final int regionChunks;

  /// Opaque terrain material used for solid blocks.
  final TerrainMaterial matSolid;

  /// Double-sided terrain material used for cutout geometry such as foliage.
  final TerrainMaterial matCutout;

  /// Alpha-blended double-sided material used for liquid surfaces.
  final TerrainMaterial matLiquid;

  /// Unlit full-bright material used for emissive glow faces.
  final UnlitMaterial matGlow;

  final Map<ChunkPos, _ShiftedChunk> _chunks = {};
  final Map<ChunkPos, _RegionSlot> _regions = {};
  final Map<ChunkPos, int> _dirtyLayers = {};
  final TerrainVisibilityCuller _visibilityCuller = TerrainVisibilityCuller();
  final Aabb3 _cullAabb = Aabb3();
  final Vector3 _cullCenter = Vector3.zero();
  final Vector3 _cullHalf = Vector3.zero();
  bool _frameAdvancedExternally = false;
  int _visibleRegionCount = 0;

  /// Tests only: number of render layers rebuilt during the most recent [rebuild] call.
  @visibleForTesting
  int lastRebuiltLayerCount = 0;

  final QuarantinedBufferPool<scene_gpu.DeviceBuffer> _recordPool;

  /// The number of chunks currently stored in this view.
  int get chunkCount => _chunks.length;

  /// The number of active render regions attached to [root].
  int get regionCount => _regions.length;

  /// The number of active render regions currently marked visible after [updateVisibility].
  int get visibleRegionCount => _visibleRegionCount;

  /// The number of active render regions currently culled by [updateVisibility].
  int get culledRegionCount => _regions.length - _visibleRegionCount;

  /// The number of regions with dirty layers awaiting [rebuild].
  int get pendingRegions => _dirtyLayers.length;

  /// The total number of rendered terrain quads across all active regions.
  int get totalQuadCount => _regions.values.fold(0, (sum, slot) => sum + slot.totalQuads);

  /// The number of GPU buffers currently held in the internal record pool.
  int get pooledBufferCount => _recordPool.pooledBufferCount;

  /// Advances the GPU buffer quarantine frame fence once per rendered frame.
  void advanceFrame() {
    _frameAdvancedExternally = true;
    _recordPool.advanceFrame();
  }

  /// Updates the sky-light intensity multiplier across all lit terrain materials.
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

  static Uint32List _shiftOnce(Uint32List src, int dx, int dz) {
    if (src.isEmpty || (dx == 0 && dz == 0)) return src;
    final out = Uint32List(src.length);
    for (var i = 0; i < src.length; i += 3) {
      out[i] = TerrainQuadRecord.shiftChunkOffset(src[i], dx, dz);
      out[i + 1] = src[i + 1];
      out[i + 2] = src[i + 2];
    }
    return out;
  }

  static bool _quadsEqual(Uint32List a, Uint32List b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  @override
  void apply(ChunkPos pos, ChunkMeshResult surface) {
    if (surface is! TerrainChunkMesh) {
      throw ArgumentError.value(surface, 'surface', 'VoxelChunkView requires a TerrainChunkMesh');
    }
    final region = regionOf(pos);
    final dx = pos.x - region.x * regionChunks;
    final dz = pos.z - region.z * regionChunks;
    final next = _ShiftedChunk(
      solid: _shiftOnce(surface.solidQuads, dx, dz),
      cutout: _shiftOnce(surface.cutoutQuads, dx, dz),
      glow: _shiftOnce(surface.glowQuads, dx, dz),
      liquid: _shiftOnce(surface.liquidQuads, dx, dz),
      sectionVisibility: surface.sectionVisibility,
      minY: surface.minY,
      maxY: surface.maxY,
      faces: surface.faces,
    );
    final prev = _chunks[pos];
    _chunks[pos] = next;

    var changed = 0;
    if (prev == null) {
      if (next.solid.isNotEmpty) changed |= 1 << 0;
      if (next.cutout.isNotEmpty) changed |= 1 << 1;
      if (next.glow.isNotEmpty) changed |= 1 << 2;
      if (next.liquid.isNotEmpty) changed |= 1 << 3;
      if (changed == 0 && !_regions.containsKey(region)) changed = _allLayersMask;
    } else {
      if (!_quadsEqual(prev.solid, next.solid)) changed |= 1 << 0;
      if (!_quadsEqual(prev.cutout, next.cutout)) changed |= 1 << 1;
      if (!_quadsEqual(prev.glow, next.glow)) changed |= 1 << 2;
      if (!_quadsEqual(prev.liquid, next.liquid)) changed |= 1 << 3;
    }
    if (changed != 0) {
      _dirtyLayers[region] = (_dirtyLayers[region] ?? 0) | changed;
    }
  }

  @override
  void remove(ChunkPos pos) {
    final prev = _chunks.remove(pos);
    if (prev == null) return;
    final region = regionOf(pos);
    var changed = 0;
    if (prev.solid.isNotEmpty) changed |= 1 << 0;
    if (prev.cutout.isNotEmpty) changed |= 1 << 1;
    if (prev.glow.isNotEmpty) changed |= 1 << 2;
    if (prev.liquid.isNotEmpty) changed |= 1 << 3;
    if (changed == 0) changed = _allLayersMask;
    _dirtyLayers[region] = (_dirtyLayers[region] ?? 0) | changed;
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

  static Uint32List? _mergePreShifted(List<_ShiftedChunk> members, int layerIndex) {
    var totalWords = 0;
    for (final c in members) {
      totalWords += c.layer(layerIndex).length;
    }
    if (totalWords == 0) return null;
    final out = Uint32List(totalWords);
    var dst = 0;
    for (final c in members) {
      final src = c.layer(layerIndex);
      if (src.isEmpty) continue;
      out.setRange(dst, dst + src.length, src);
      dst += src.length;
    }
    return out;
  }

  /// Rebuilds dirty regions closest to [near] within [budgetUsec].
  void rebuild(ChunkPos near, {int budgetUsec = rebuildBudgetUsec}) {
    lastRebuiltLayerCount = 0;
    if (!_frameAdvancedExternally) {
      _recordPool.advanceFrame();
    }
    _frameAdvancedExternally = false;
    if (_dirtyLayers.isEmpty) {
      _recordPool.trimReady();
      return;
    }
    final watch = Stopwatch()..start();
    final centre = regionOf(near);
    int d2(ChunkPos r) => (r.x - centre.x) * (r.x - centre.x) + (r.z - centre.z) * (r.z - centre.z);
    final order = _dirtyLayers.keys.toList()..sort((a, b) => d2(a).compareTo(d2(b)));
    var built = 0;
    for (final region in order) {
      final members = _members(region);
      if (members.isNotEmpty) {
        if (built > 0 && watch.elapsedMicroseconds >= budgetUsec) continue;
        final mask = _dirtyLayers[region] ?? _allLayersMask;
        _build(region, members, mask);
        built += 1;
      } else {
        _releaseRegion(region);
      }
      _dirtyLayers.remove(region);
    }
    _recordPool.trimReady();
  }

  List<_ShiftedChunk> _members(ChunkPos region) => [
    for (var dx = 0; dx < regionChunks; dx++)
      for (var dz = 0; dz < regionChunks; dz++)
        ?_chunks[(x: region.x * regionChunks + dx, z: region.z * regionChunks + dz)],
  ];

  void _releaseLayer(_RegionSlot slot, int layerIndex) {
    final oldChild = slot.layerNodes[layerIndex];
    if (oldChild != null) {
      slot.node.remove(oldChild);
      slot.layerNodes[layerIndex] = null;
    }
    final oldGeom = slot.layerGeoms[layerIndex];
    if (oldGeom != null) {
      oldGeom.releaseBuffer();
      slot.layerGeoms[layerIndex] = null;
    }
    slot.layerQuads[layerIndex] = 0;
  }

  void _releaseRegion(ChunkPos region) {
    final slot = _regions.remove(region);
    if (slot == null) return;
    if (slot.node.visible && _visibleRegionCount > 0) {
      _visibleRegionCount--;
    }
    for (var i = 0; i < 4; i++) {
      _releaseLayer(slot, i);
    }
    root.remove(slot.node);
  }

  /// Updates [Node.visible] on every active terrain region using Tommaso
  /// Checchi 15-bit [SectionVisibilityMask] cave culling from [cameraPosition],
  /// optionally combined with a camera [frustum] and directional [lightTravel]
  /// so off-frustum shadow casters remain visible when they cast into view.
  ///
  /// Steady-state calls perform zero heap allocations when [lightTravel] is null.
  void updateVisibility(Vector3 cameraPosition, {Frustum? frustum, Vector3? lightTravel}) {
    if (_regions.isEmpty || _chunks.isEmpty) {
      _visibleRegionCount = 0;
      return;
    }

    var minCx = 1 << 30;
    var maxCx = -(1 << 30);
    var minCz = 1 << 30;
    var maxCz = -(1 << 30);
    for (final pos in _chunks.keys) {
      if (pos.x < minCx) minCx = pos.x;
      if (pos.x > maxCx) maxCx = pos.x;
      if (pos.z < minCz) minCz = pos.z;
      if (pos.z > maxCz) maxCz = pos.z;
    }

    final shadowFrustum = frustum != null && lightTravel != null && lightTravel.length2 > 1e-12
        ? VoxelFrustum(frustum, lightTravel)
        : null;
    final light = shadowFrustum != null ? lightTravel!.normalized() : null;
    final maxTravel = light == null
        ? 0.0
        : (light.y < -1e-6
              ? ChunkSize.sizeY / -light.y
              : (maxCx - minCx + maxCz - minCz + 2) * ChunkSize.sizeX + ChunkSize.sizeY.toDouble());

    _visibilityCuller.cull(
      cameraX: cameraPosition.x,
      cameraY: cameraPosition.y,
      cameraZ: cameraPosition.z,
      minCx: minCx,
      maxCx: maxCx,
      minCz: minCz,
      maxCz: maxCz,
      sectionMasksAt: (cx, cz) => _chunks[(x: cx, z: cz)]?.sectionVisibility,
      intersectsFrustum: frustum == null
          ? null
          : shadowFrustum != null
          ? (minX, minY, minZ, maxX, maxY, maxZ) {
              _cullCenter.setValues((minX + maxX) * 0.5, (minY + maxY) * 0.5, (minZ + maxZ) * 0.5);
              _cullHalf.setValues((maxX - minX) * 0.5, (maxY - minY) * 0.5, (maxZ - minZ) * 0.5);
              return shadowFrustum.sees(_cullCenter, _cullHalf) ||
                  shadowFrustum.castsIntoView(_cullCenter, _cullHalf, maxTravel: maxTravel);
            }
          : (minX, minY, minZ, maxX, maxY, maxZ) {
              _cullAabb.min.setValues(minX, minY, minZ);
              _cullAabb.max.setValues(maxX, maxY, maxZ);
              return frustum.intersectsWithAabb3(_cullAabb);
            },
    );

    var visibleCount = 0;
    for (final entry in _regions.entries) {
      final region = entry.key;
      final baseCx = region.x * regionChunks;
      final baseCz = region.z * regionChunks;
      var regionVisible = false;
      for (var dx = 0; dx < regionChunks && !regionVisible; dx++) {
        final cx = baseCx + dx;
        for (var dz = 0; dz < regionChunks; dz++) {
          if (_visibilityCuller.isChunkVisible(cx, baseCz + dz)) {
            regionVisible = true;
            break;
          }
        }
      }
      entry.value.node.visible = regionVisible;
      if (regionVisible) visibleCount++;
    }
    _visibleRegionCount = visibleCount;
  }

  void _build(ChunkPos region, List<_ShiftedChunk> members, int dirtyMask) {
    var slot = _regions[region];
    var rebuildMask = dirtyMask;
    if (slot == null) {
      final node = Node(name: 'region_${region.x}_${region.z}')
        ..position = Vector3(
          region.x * regionChunks * ChunkSize.sizeX.toDouble(),
          0,
          region.z * regionChunks * ChunkSize.sizeZ.toDouble(),
        );
      slot = _RegionSlot(node);
      _regions[region] = slot;
      root.add(node);
      _visibleRegionCount++;
      rebuildMask = _allLayersMask;
    }

    var minY = double.infinity;
    var maxY = double.negativeInfinity;
    for (final c in members) {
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

    final materials = <Material>[matSolid, matCutout, matGlow, matLiquid];
    for (var layer = 0; layer < 4; layer++) {
      if ((rebuildMask & (1 << layer)) == 0) continue;
      _releaseLayer(slot, layer);
      final merged = _mergePreShifted(members, layer);
      if (merged == null) continue;
      lastRebuiltLayerCount++;
      slot.layerQuads[layer] = merged.length ~/ 3;
      if (TerrainMaterial.loaded) {
        final geom = InstancedTerrainGeometry(merged, bounds, pool: _recordPool);
        slot.layerGeoms[layer] = geom;
        final child = Node(mesh: Mesh(geom, materials[layer]));
        if (layer != 3) child.shadowStatic = true;
        slot.node.add(child);
        slot.layerNodes[layer] = child;
      } else {
        final child = Node();
        slot.node.add(child);
        slot.layerNodes[layer] = child;
      }
    }
  }

  /// Releases all region GPU buffers and disposes the buffer pool.
  void dispose() {
    for (final region in _regions.keys.toList()) {
      _releaseRegion(region);
    }
    _chunks.clear();
    _dirtyLayers.clear();
    _recordPool.dispose();
  }
}
