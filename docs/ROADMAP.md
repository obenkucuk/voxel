# `voxel_engine`, `voxel_scene` & `cube` Mimari ve Geliştirme Yol Haritası

## Mimari Özet (Mevcut Durum)

- **`packages/voxel_engine` (Saf Dart — `strict-casts` / `strict-inference` / `strict-raw-types` + `public_member_api_docs`):**
  - `core`: `16³` adaptif paletli `VoxelChunk` (`empty` / `uniform` / `sparse≤48` / `palette≤256` / `direct` + `1-bit` ve `4³` doluluk maskeleri), ortak `VoxelGridReader` / `VoxelChunkReader` (`VoxelModel`, `VoxelWorldGrid`, `VoxelMaskGrid`), `_flatChunks` destekli `VoxelMaskGrid`, `BoundedChunkTable<T>`, `LruCache<K, V>`, `PackedChunkKey` / `PackedChunkPos`, `QuarantinedBufferPool`, `package:listen` tabanlı `VoxelDocument`.
  - `meshing`: 32-bit binary greedy `VoxelMesher` (`32³` bölge + artımlı `roundedCubes`), `meshMaskRegions` ve `ChunkMesher` (`12B` instanced terrain + `TerrainLightSolver` + `TerrainVisibilityBuilder` + `TerrainMesherScratch`).
  - `shape`: `VoxelBlockShape`, `VoxelAnalyticalShape`, `RoundedBoxSurface`, `VoxelShapePrimitive`.
  - `spatial`: `raycastVoxels`, `ParallelOrderedRaycaster`, `raycastVoxelShape` + `VoxelRayIndex`, 8-bin SAH `VoxelShapeBvh`, `VoxelRaycast`, SIMD `VoxelFrustum`, `VoxelBody`.
  - `streaming` & `worker`: `ChunkStreamer` (`QueueList`), `ChunkWorkerPool`, Squadron tabanlı `VoxelWorkerPool`.
  - `codec`, `worldgen`, `simulation`, `signals`, `content`, `net`: MagicaVoxel `.vox` (`SIZE`/`XYZI`/`RGBA`/`nTRN`/`nGRP`/`nSHP`/`LAYR`), `VXC1` (v2/v3), `VOX1`, 4×4×4 trilinear mağara + `VoxelPrefab` worldgen, A* `Pathfinder`, `LiquidFlow`, `SignalNetwork`, `NetConnection` (`ListQueue`).
- **`packages/voxel_scene` (`flutter_scene`):**
  - `board`: `VoxelRenderer` (`VoxelRendererConfig`, `VoxelRendererProfile`, `VoxelColdCache`, `VoxelLodRecovery`, `VoxelRegionHeap`, `VoxelUploadQueue`, `VoxelMeshDispatcher`), `VoxelGeometry` (`12B` instanced `VoxelFaces` & `VoxelRounded`, 36-index gölge vekili).
  - `terrain`: `VoxelChunkView` (15-bit Checchi mağara ayıklama + katman bazlı birleştirme), `InstancedTerrainGeometry` (`depthOnlyVertex` destekli), `TerrainMaterial`.

## Doğrulama & Benchmark Kapısı

```bash
bash scripts/verify.sh
fvm dart compile exe packages/voxel_engine/tool/benchmark_suite.dart -o /tmp/voxel_bench && /tmp/voxel_bench
```

---

## Yol Haritası: Denetim Bulguları ve Geliştirme Dalgaları

### Dalga 1 — Doğruluk Hataları (Bug), Yüksek Getirili Performans & Hızlı Temizlik (P0 / P1)

#### 1.1 Doğruluk ve Kenar Durum Düzeltmeleri
- [x] **MagicaVoxel çok modelli döndürme/yansıtma/başlık doğrulaması (`vox_reader.dart`):** `MAIN` başlık doğrulaması ve `nSHP` `_flip` özniteliği desteği eklenirken `ogt_vox` standardındaki `nTRN` `size ~/ 2` pivotu korunarak çok modelli yerleştirmelerin tutarlı hale getirilmesi.
- [x] **`ChunkMesher` paylaşılan scratch bellek kirlenmesi (`terrain_chunk_mesher.dart`, `terrain_mesher_scratch.dart`):** Isolate genelinde paylaşılan `TerrainMesherScratch.shared()` kullanılırken temizleme sınırı olan `_prevTopY`'nin `ChunkMesher` instance alanı yerine `TerrainMesherScratch` içine taşınması (aynı isolate'te birden fazla mesher çalıştığında üst Y katmanlarında eski blok/ışık verisi kalmasının önlenmesi).
- [x] **`terrainSentinelId = 255` çakışması (`terrain_chunk_mesher.dart`, `voxel_block_table.dart`, `block_registry.dart`):** Sınır duvarı için ayrılan `255` ID'si ile 256. kayıtlı bloğun çakışıp şeffaf bloğun opak sayılmasının engellenmesi (maksimum blok ID sınırının `0..254` olarak doğrulanması veya sentinel değerinin ayrılması).
- [x] **`VoxelChunkView` kadraj dışı güneş gölgesi kırpılması (`voxel_chunk_view.dart`):** `updateVisibility` içinde kamera frustum'u dışındaki bölgelerde `node.visible = false` yapıldığında sahneye düşen güneş gölgelerinin aniden yok olmasının (`VoxelRenderer.castsIntoView` benzeri ışık yönü uzatmasıyla) düzeltilmesi.
- [x] **Web `2^53` tamsayı taşmaları (`fast_noise_lite.dart`, `world_math.dart`, `terrain_mesher_scratch.dart`):** 32×32-bit asal çarpımların JS `double` hassasiyetini (`2^53`) aşması nedeniyle Web ve Native'in aynı seed ile farklı dünya/renk tonu üretmesinin 16-bit parçalı `imul32` çarpımıyla giderilmesi.
- [x] **`VoxelModel._durabilityOverrides` eksen sınırı ve `VoxelBody` / `MiningRules` korumaları (`voxel_model.dart`, `voxel_body.dart`, `mining.dart`):** Hücre koordinatı paketlemesinde `131071` üstü eksen taşmasının önlenmesi; `VoxelBody.move` içinde yüksek hız / frame takılmalarında ince bloklardan (`0.1875` panel, `0.5` slab) geçmeyi önleyen swept-AABB / alt-adım çözümü; `MiningRules.mineTime` içinde `tier` dizi sınırı kontrolü.

#### 1.2 Yüksek Getirili CPU, Bellek ve Isolate Performans Kazanımları
- [x] **Worker artımlı (incremental) `VoxelMesher` `O(1)` chunk atlama düzeltmesi (`voxel_mesher.dart`):** `_RegionMeshCache._cachedChunks` içindeki `chunk is VoxelChunk` kontrolü Squadron worker'da `VoxelChunkSnapshot` geldiği için her zaman `false` dönüyor; `VoxelChunkReader` + revizyon eşleşmesiyle tek blok değişiminde değişmemiş 7 komşu chunk'taki `~87.5%` gereksiz hücre okumasının kaldırılması.
- [x] **`VoxelWorkerPool.scheduleScanVisibility` optimizasyonu (`voxel_worker_pool.dart`):**
  1. `model.revision` ve model referansı değişmediğinde kamera dönüşlerinde UI isolate'teki tüm `chunkKeys` taramasının `O(1)`'de atlanması,
  2. Renkli `snapshotBytes()` (`4–16 KB/chunk`) yerine yalnızca `520 B` (`1-bit cells + coarse4`) doluluk maskesinin transfer edilmesi (`8×–31×` daha küçük yük),
  3. Doğrudan `VoxelMaskGrid` / `VoxelGridReader` kabul edilerek arka plan taramasında `VoxelModel` klonunun kaldırılması.
- [x] **Native C `zlib` (`gzip.decode`) ile hızlı `.vxc.gzip` açılışı (`voxel_compiled_codec.dart`):** Web dışı platformlarda saf Dart `package:archive` `GZipDecoder` yerine koşullu `dart:io` `gzip.decode` kullanılarak seviye/model açılışında `5×–15×` hızlanma sağlanması.
- [x] **`VoxelChunk` unboxed palet ve tembel (lazy) `_colorIndices` (`voxel_chunk.dart`):** `_palette`'in kutulu `List<int>` yerine `Uint32List` yapılması; `fromCompiledBytes` sırasında yalnızca yazma anında gereken `_colorIndices` haritasının tembel (`HashMap` olarak) üretilmesi; `fromBlockIds` içinde boş/tek-renk dilimler için sıfır-tahsisli ön tarama; `fillLayerRows` ve `resize` işlemlerinin chunk bazlı toplu hale getirilmesi.
- [x] **Mesher sıcak döngü tahsis ve sıfırlama temizliği (`voxel_mesher_scratch.dart`, `voxel_mesher_writer.dart`, `voxel_rounded_mesher.dart`):** `step == 1` keskin mesh üretiminde gereksiz `157 KB` `_blocks.fillRange` sıfırlamasının atlanması; `_MeshWriter` buffer katlama zincirinin yeniden kullanılabilir scratch tamponuna alınması; boş `renderColors` durumunda hash araması ve `MapEquality` maliyetinin atlanması (`roundedCubes` modunda gömülü iç hücreler yiv/derz görsel bütünlüğü için kasıtlı olarak korunmuştur).
- [x] **Raycast sıcak döngü iyileştirmeleri (`voxel_raycast.dart`, `voxel_shape_raycast.dart`, `voxel_ray_index.dart`, `rounded_box_surface.dart`, `voxel_shape_bvh.dart`):** `raycastVoxels` içinde `VoxelChunkOccupancy` (`coarse4` + `cells`) kullanımı; `raycastVoxelShape` içinde ışın başına `VoxelRayCursor` heap tahsisinin, sabit `pitch == 1.0` bölmelerinin ve iç döngü FP bölmelerinin (`* invD` ve ışın-sabiti düzlem paydalarıyla) kaldırılması; `VoxelShapeBvh.obstructs` içinde yakın-çocuktan-uzağa (front-to-back) gezinme.
- [x] **Terrain mesher, ışık çözücü ve `ChunkStreamer` bellek daraltma (`terrain_chunk_mesher.dart`, `terrain_light_solver.dart`, `chunk_streamer.dart`):** `List<bool>` (`opaque256`, `skippableOpaque256`) tablolarının `Uint8List(256)` yapılması; `_scanChunkCells` içinde blok özellik bayrak LUT'u ile gereksiz float palet okumalarının atlanması; `(sky << 4) | block` ışık kanallarının tek `32 KB` `Uint8List`'te paketlenmesi (`64 KB → 32 KB/chunk`); `4 MB` BFS kuyruğunun `inQueue` bitset + halka tampon ile `~576 KB`'a indirilmesi (`VoxelChunkView` kısmi bölge yeniden inşaları için kaydırılmış CPU dizilerini kasıtlı olarak korur).
- [x] **`VOX1` (`VoxelSnapshotCodec`) ve Native `packModel` iyileştirmesi (`voxel_snapshot_codec.dart`, `voxel_worker_buffers_native.dart`):** `VOX1` encode sırasında kısmi dolu (`<4096`) paletli chunk'ların `6×` (`24.5 KB`) şişmesinin giderilmesi, seyrek/paletli chunk encode ve decode yollarının `4096` tekil `set()` yerine doğrudan kurulması; Native worker transferlerinde canlı `VoxelModel` nesne grafiği kopyası yerine kompakt ikili aktarım kullanılması.

#### 1.3 `cube` Uygulama Boyutu (`~35.4 MiB` Kazanç) ve Ölü Shader / Aday Kod Temizliği
- [x] **`cube` paketinden ham `.vox` kaynaklarının çıkarılması (`cube/pubspec.yaml`):** Derlenmiş `.vxc.gzip` (`~1.1 MiB`) dosyaları varken uygulama paketine giren `assets/vox/*.vox` (`33.3 MiB`) ve `assets/level_models/*.vox` (`2.15 MiB`) kaynaklarının `tool/` altına taşınarak bundle boyutunun `~35.4 MiB` küçültülmesi; kampanya paketlerinde de kaynak SHA-256 doğrulamasının etkinleştirilmesi.
- [x] **Shader gölgeleme (shadowing) ve ölü `pitch` / joint / candidate temizliği (`voxel_scene` & `cube`):**
  - `cube/shaders/voxel_faces.vert` ve `voxel_faces_candidate.vert` dosyalarının `voxel_scene` shader paketini ezmesinin sonlandırılması,
  - `voxel_faces.vert` içindeki ölü ve `root` ölçeklendiğinde (`scale != 1`) `+` yüzleri bozan `parity / pitch` matematiğinin temizlenmesi,
  - Sabit `pitch == 1.0` nedeniyle işlevsiz kalan `core_fraction` / `setJointShadingEnabled` / `JointIntegral` / `filler_color`, `voxel_candidate.fmat`, `VoxelRenderFeatures.optimizedJoints` ve 3 ayrı `.fmat` dosyasında kopyalanan GLSL ışık bloklarının sadeleştirilmesi.

---

### Dalga 2 — Paket Mimarisi, API Sınırları, GPU Gölge Hattı & Kalite Kapıları (P1 / P2)

- [x] **Çekirdek motor ile RPG/sandbox oyun kitinin ayrılması (`packages/voxel_engine` → `packages/voxel_gameplay`):** `core`, `meshing`, `shape`, `spatial`, `codec`, `worker`, `streaming` çekirdeğinin yalın tutulup; `content/*` (`glider`, `food`, `armor`, `crafting`, `loot`, `inventory`), `signals/*`, `simulation/*`, `worldgen/structures/*` ve `net/*` modüllerinin ayrı bir workspace paketine taşınması (`VoxelModel` üzerindeki statik `VoxelBoxModel` yönlendirmeleri dahil).
- [x] **Barrel (`export`) hijyeni ve tam Web (`dart2js` / `dart2wasm`) uyumluluğu:**
  - `net.dart` içindeki koşulsuz `dart:io` bağımlılığının koşullu export veya ayrı paketle izole edilerek `voxel_engine.dart` ve `voxel_scene.dart` ana barrel'larının Web'de derlenir hale getirilmesi,
  - `core.dart` içinden `simulation`, `streaming`, `spatial`, `edit_delta_codec` ve `terrain_chunk_mesher` yeniden-exportlarının çıkarılması; `lib/src/` içindeki gizli `export` satırlarının kaldırılması; `voxel_scene` için bağımsız `listen.dart` barrel'ı eklenmesi,
  - `worker.dart` içindeki iç protokol sembollerinin (`packBytes`, `VoxelWorkerCommand`, `VoxelWorkerService` vb.) dış yüzeyden gizlenmesi ve `architecture_test.dart`'ın `lib/*.dart` barrel'larını da denetlemesi.
- [x] **Üçüncü parti ve iç tip sızıntılarının kapatılması (`squadron`, `flutter_scene/src`):**
  - `VoxelWorkerPool` public metotlarının Squadron `ValueTask<T>` ve exception tipleri yerine motorun kendi hafif iptal edilebilir görev tipini döndürmesi (`cube`'un doğrudan `squadron` bağımlılığının kaldırılması),
  - `voxel_scene` public imzalarında (`VoxelChunkView.recordPool`, `board.dart` içindeki `voxel_gpu_buffers.dart` exportları) sızan `flutter_scene/src/gpu/gpu.dart` iç tiplerinin kapsüllenmesi ve `instanced_terrain_geometry.dart`'taki dosya geneli `ignore_for_file` baskılamasının satır bazına daraltılması.
- [x] **Koordinat tiplerinin birleştirilmesi ve ölü mimari adaların temizliği:**
  - `VoxelCell`, `ChunkKey`, `IVec3`, `PackedChunkKey` vb. 8 farklı tamsayı koordinat temsilinin sıfır maliyetli `extension type` (`CellCoord`, `ChunkCoord`, `RegionCoord`) ile tip-güvenli hale getirilmesi,
  - Üretimde çağrıcısı olmayan `VoxelWorldGrid` / `VoxelWorldQuery`, `VoxelShapePrimitive` ve `VoxelRayIndex._depthPages` yapılarının entegre edilmesi veya silinmesi; `VoxelShapeKind` kutu ölçülerinin tek kaynakta toplanması; `VoxelMaskGrid`'in `BoundedChunkTable` ile birleştirilmesi; `ChunkWorkerPool` ile `VoxelWorkerPool` ikiliğinin giderilmesi.
- [x] **`_VoxelBatch` `depthOnlyVertex`, `depthBias` ve birinci sınıf `VoxelMaterial` (`voxel_scene`):**
  - `InstancedTerrainGeometry`'de olduğu gibi `_VoxelBatch` için de sRGB `pow(2.4)` ve normal hesabını atlayan hafif `depthOnlyVertex` gölge/derinlik shader'ı eklenmesi ve `depthBias` parametresinin bağlanması,
  - Board yüzey malzemesinin `voxel_scene` içinde birinci sınıf kapsüllenmesi; `VoxelRenderer` üzerindeki mükerrer `VoxelRendererConfig` sabitlerinin kaldırılması; `tool/build_shaders.dart` içindeki sabit `darwin-x64` yolunun tüm masaüstü mimarileriyle uyumlu hale getirilmesi.
- [x] **Statik analiz ve test kapsamının sertleştirilmesi:**
  - Kök ve paket `analysis_options.yaml` dosyalarına `comment_references`, `avoid_dynamic_calls`, `unawaited_futures`, `@immutable` / `@internal` disiplinlerinin eklenmesi; `fast_noise_lite.dart` ve `spatial.dart` dokümantasyon referanslarının düzeltilmesi,
  - `voxel_engine/test/` içindeki 15 test dosyasının `src/` yerine public barrel importlarına geçirilmesi; `shader_bundle_test.dart`'ın `voxel.shaderbundle` sembollerini ve derleme güncelliğini doğrulaması; `voxel_scene/src/scene/*` bileşenleri için birim testlerin tamamlanması.

---

### Dalga 3 — MagicaVoxel Ekosistem Zenginliği ve İleri Seviye Yetenekler (P2 / Opsiyonel)

- [x] **Temiz `.vox` sahne grafiği round-trip ve motor/oyun ayrımı (`vox_reader.dart`, `vox_writer.dart`):**
  - `writeVox` içindeki oyun-özel `'CUBE'` chunk'ının genel amaçlı `extraChunks` mekanizmasına dönüştürülmesi ve `readVoxScene` tarafından okunabilmesi (`cube`'un ham byte taramasından kurtarılması),
  - `readVox`'un sabit `(+4, +8, +4)` boşluk yerine opsiyonel çerçeveleme alması ve çok modelli `nTRN`/`nGRP`/`nSHP` sahne grafiği yazabilen Dart `.vox` yazıcısı ile `cube` Python scriptlerinin ve oyun-içi editör dışa aktarımının birleştirilmesi.
- [x] **MagicaVoxel `MATL` (PBR), `IMAP`, `LAYR` ve `rCAM` desteği:**
  - `MATL` (`_metal`, `_rough`, `_emit`, `_flux`, `_glass`, `_alpha`, `_ior`) ve `IMAP` chunk'larının `VoxScene` içinde `256` elemanlı malzeme tablosu olarak ayrıştırılması; palet/malzeme indeksinin render hattına taşınarak metalik, ışıldayan (emissive) ve yarı saydam/cam voksel malzemelerinin doğrudan desteklenmesi,
  - `rCAM` kamera chunk'larının `VoxelViewPreset`'e ve `nSHP` model `_flip` özniteliklerinin okuyucuya eklenmesi.

---

### Dalga 4 — İleri Seviye CPU/GPU Performans, Bellek Bant Genişliği ve Test Hijyeni

- [x] **4.1 Bit-Exact CPU Meshing, Artımlı Önbellek ve `VoxelBoxModel` Greedy Hızlandırması (`voxel_engine`):**
  - `_RegionMeshCache.syncAndDiff` ve `_meshRoundedRegionCached` içindeki `4,096` hücrelik skaler taramanın `VoxelChunkOccupancy` bitmask farkı (`newBits | oldBits` + `ctz32`) ve `rowOcc` (`Uint32List(1024)`) ile değiştirilmesi,
  - `_CompositeScratch.buildDirectOccupancy` içindeki hücre-bazlı `ctz32` transpoz döngüsünün dallanmasız `32×32` bit-matris transpozu (`transpose32x32`) ve `VoxelStorageMode.uniform` toplu doldurma ile hızlandırılması; `_loadRoundedBlocks` içindeki okunmayan halo taramasının kaldırılması,
  - `VoxelBoxModel.arrays` içindeki `12×` `Map<IVec3, Vector3>` hash aramasının yoğun 3B ızgara ve eş-renkli 2B greedy yüz birleştirmesiyle değiştirilmesi.
- [x] **4.2 `_VoxelBatch` `8 Byte` (`uint32x2`) GPU Instance Kaydı (`voxel_engine`, `voxel_scene`, `cube`):**
  - `VoxelMeshPart.records` yapısının `12 byte` (`float32x3`) yerine `8 byte` (`uint32x2`) tamsayı GPU formatına geçirilerek GPU tamponlarının ve worker transferlerinin **%33** küçültülmesi.
- [x] **4.3 `cube` Sıfır-GC İpucu Önbelleği ve Test/Analiz Hijyeni (`cube`):**
  - `VoxelFaceHintCache` tahsislerinin ve kapanış (closure) ek yükünün temizlenmesi (`Uint32List(128)` bitmask havuzu, `ctz32`, önden getirilen komşu chunk okuyucuları, sıfır-yineleyici yüz görünümü), `cube` içindeki önceden mevcut kırık testlerin (`level_route_restoration_test`, `pre_level_booster_card_test`, `SimDaemonServer`) ve 5 statik analiz uyarısının düzeltilmesi.
