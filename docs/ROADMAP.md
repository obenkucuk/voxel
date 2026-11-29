# `voxel_engine` & `voxel_scene` Mimari ve Güncel Yol Haritası

## Mimari Özet

- **`packages/voxel_engine` (Pure Dart — Web + Native, sıfır Flutter bağımlılığı):**
  - `core`: `16³` paletli `VoxelChunk`, ortak `VoxelGridReader`/`VoxelChunkReader` (`VoxelModel`, `VoxelWorldGrid`, `VoxelMaskGrid`), `VoxelQuery` (`ChunkStreamer`, `VoxelWorldQuery`), `BoundedChunkTable<T>`, `LruCache<K, V>`, `PackedChunkKey`/`PackedChunkPos`, `QuarantinedBufferPool`, `package:listen` tabanlı `VoxelDocument`.
  - `meshing`: 32-bit binary greedy `VoxelMesher` (32³ bölge + `roundedCubes`) ve `ChunkMesher` (12B instanced terrain + `TerrainLightSolver` + `TerrainVisibilityBuilder` + `TerrainMesherScratch`).
  - `shape`: `VoxelBlockShape`, `VoxelAnalyticalShape`, `RoundedBoxSurface`, `sealed class VoxelShapePrimitive`.
  - `spatial`: Tek giriş noktası `spatial.dart` — `raycastVoxels`, `ParallelOrderedRaycaster`, `raycastVoxelShape` + `VoxelRayIndex`, 8-bin SAH `VoxelShapeBvh`, `raycastBlocks`, SIMD `VoxelFrustum`, `VoxelBody`.
  - `streaming` & `worker`: Web + Native uyumlu `ChunkWorkerPool` (`LruCache`), `ChunkStreamer` (`QueueList`), Squadron `VoxelWorkerPool`.
  - `codec`, `worldgen`, `simulation`, `signals`, `content`, `net`: `.vox`, `VXC1`, `VOX1`, 4×4×4 trilinear mağara + prefab worldgen, A* `Pathfinder`, `LiquidFlow`, `SignalNetwork`, `NetConnection` (`ListQueue`).
- **`packages/voxel_scene` (`flutter_scene`):**
  - `board`: `VoxelRenderer` (`const VoxelRendererConfig`, `VoxelRendererProfile`, `VoxelColdCache`, `VoxelLodRecovery`, `VoxelRegionHeap`, `VoxelUploadQueue`, `VoxelMeshDispatcher`), `VoxelGeometry` (tek `material` hattı, 12B instanced `VoxelFaces` & `VoxelRounded`, 36-index shadow proxy).
  - `terrain`: `VoxelChunkView`, `InstancedTerrainGeometry`, `TerrainMaterial` (ortak `createVoxelGpuBufferPool`).

## Doğrulama & Benchmark Kapısı

```bash
bash scripts/verify.sh
fvm dart compile exe packages/voxel_engine/tool/benchmark_suite.dart -o /tmp/voxel_bench && /tmp/voxel_bench
```

## Kalan Opsiyonel İşler

- [ ] `VoxelWorkerPool.scheduleScanVisibility` için doğrudan `VoxelMaskGrid` transferi (arka plan taramasında `VoxelModel` kopyasını kaldırmak).
- [ ] `public_member_api_docs` lint'ini açıp tüm public API dokümantasyonunu tamamlamak.
- [ ] `cube` içinde kalan küçük P3 artıklarının temizliği (`BlockerMeshKey`, `VoxelBlockers.geometryRevision`, `VoxelVisibility._enclosed()`, kullanılmayan `voxel_candidate.fmat`).
