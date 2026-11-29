# `/Users/obenkucuk/dev/cube` Uyumluluk, Etki ve Değişiklik Raporu

Bu rapor; `/Users/obenkucuk/dev/cube/lib/voxel` kod tabanından çıkarılacak yeni pure-Dart `voxel_engine` ve `voxel_scene` paketlerinin mevcut `cube` bulmaca oyunuyla nasıl tam uyumlu kalacağını, **bölüm dosyalarında veri değişikliği gerekip gerekmediğini**, `VoxelShape` ortaklığını ve `cube` içinde yalnızca hangi kod noktalarının güncelleneceğini belgeler.

---

## 1. Yönetici Özeti: Bölümler ve Kayıt Dosyaları Değişecek mi?

**Hayır — Sıfır Bölüm / Asset / Kayıt Göçü Gerekiyor.**

`cube` projesinin tüm içerik ve kayıt formatları, yeni `voxel_engine`'in `16³` (`voxelChunkSize = 16`) çok-modlu chunk çekirdeğiyle **bit-seviyesinde uyumlu** kalacaktır:

| Veri / Asset Türü | İlgili Dosyalar (`cube`) | Etki Durumu |
| :--- | :--- | :--- |
| **Kaynak `.vox` Bölüm Dosyaları** | `tool/level_sources/vox/**/*.vox`, [vox_level_reader.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/game/codec/vox_level_reader.dart) | **Değişiklik yok.** `VoxReader` pure Dart `voxel_engine/codec.dart` içine taşınır; `readLevelVox` ve `CUBE` metadata bloğu `cube` tarafında aynı imzayla çalışır. |
| **Derlenmiş Bölüm Paketleri (`.vxc.gzip`)** | [voxel_compiled_codec.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/codec/voxel_compiled_codec.dart), [level_package_codec.dart](file:///Users/obenkucuk/dev/cube/lib/level/data/level_package_codec.dart), [compile_campaign_levels.dart](file:///Users/obenkucuk/dev/cube/tool/compile_campaign_levels.dart) | **Değişiklik yok.** `VXC1` v2/v3 ikili formatı ve `16³` chunk düzeni birebir korunur; mevcut `assets/levels/*.vxc.gzip` dosyaları yeniden derlenmeden okunur. |
| **Oyuncu Kayıtları (`VOX1` + SHA-256)** | [voxel_snapshot_codec.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/codec/voxel_snapshot_codec.dart), [level_save_codec.dart](file:///Users/obenkucuk/dev/cube/lib/level/data/level_save_codec.dart) | **Değişiklik yok.** `VOX1` chunk formatı ve deterministik SHA-256 `fingerprint` sıralaması korunur. |
| **Oyun İçi Mekanikler (`screw_box`, `ice`, `snake`, `blocker`)** | `lib/voxel/game/contracts/*`, `lib/voxel/game/geometry/*` | **Değişiklik yok.** Bunlar `voxel_engine`'e alınmaz; `cube` projesinin kendi oyun katmanında kalır. |

---

## 2. `VoxelShape` Ortaklığı: İki Oyun Aynı Şekil Sistemini Nasıl Paylaşır?

`cube` oyununda bloklar isteğe bağlı yuvarlatılmış köşelere (`cubeCornerRadius`) ve köşe boşluklarını kapatan iç dolguya (`seamBackingEnabled`) sahiptir ([voxel_block_shape.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/shape/voxel_block_shape.dart)); sandbox dünyasında ise keskin küpler, eğimli sıvılar, bitkiler ve `SubBox16` alt-bloklar (merdiven, basamak, çit, ray, meşale) vardır.

Bu iki ihtiyaç çatışmak yerine tek bir birleşik `VoxelShape` çatısı altında birleşir:

1. **Ortak Temel (`16³` Chunk + `32³` Region + `QuarantinedBufferPool` + `VoxelVisibility`):**
   - Her iki oyun da aynı `VoxelChunk` (`empty`/`uniform`/`sparse`/`palette`/`direct`), aynı `32³` region önbellek/öncelik yığını ([voxel_region_heap.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/rendering/voxel_region_heap.dart)), aynı GPU buffer havuzu ([voxel_gpu_buffers.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/rendering/voxel_gpu_buffers.dart)) ve aynı kamera + güneş-gölge frustum ayıklamasını ([voxel_visibility.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/spatial/voxel_visibility.dart)) kullanır.
2. **Stil Dalı A — `RoundedCube` (`cube` pahlı küpler, isteğe bağlı olarak sandbox'ta da açılabilir):**
   - `cubeCornerRadius > 0` olduğunda [rounded_box_template.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/shape/rounded_box_template.dart), `VoxelRounded` vertex shader ([voxel_rounded.vert](file:///Users/obenkucuk/dev/cube/shaders/voxel_rounded.vert)), `seamBacking` şerit/kapakları ve gölge pass'inde `7.67×` daha az üçgen çizen `selectRoundedDraw` vekili ([voxel_geometry.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/rendering/voxel_geometry.dart#L22-L43)) ile [voxel_shape_raycast.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/spatial/voxel_shape_raycast.dart) devreye girer.
3. **Stil Dalı B — `Sharp / Terrain / SubBox16` (Sandbox varsayılanı ve `cubeCornerRadius == 0`):**
   - 32-bit binary greedy mesher ([voxel_greedy_mesher.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/meshing/voxel_greedy_mesher.dart#L26-L104)) üzerinden akar ve **12-byte bit-packed `face_record`** üretir.
   - `SubBox16` tanımı sayesinde hem sandbox merdiven/basamak/çitleri hem de `cube` içindeki özel duvar/engel geometrileri aynı instanced pipeline ile çizilebilir ve ışın izlenebilir (`raycast`).

### 2.1 `cube` Özel Nesnelerinin (`Duvar`, `Buz`, `Blocker`, `Anahtar`, `Kapı`, `Yılan`) 3-Katmanlı Motor Mimarisiyle Eşleşmesi

| `cube` Nesnesi | Açık Dünya Karşılığı | Ortak Motor Mekanizması | `cube`'da Kalan Oyun Kuralı |
| :--- | :--- | :--- | :--- |
| **Duvar (`Wall`) & Buz (`IceCover`)** | **Su / Cam** (`Layered Greedy Pass`) | [voxel_walls.dart](file:///Users/obenkucuk/dev/cube/lib/scene/objects/voxel_walls.dart) içindeki 72 B/vertex özel mesher yerine ortak 32-bit binary greedy mesher + 12-byte instanced quad hattından kendi materyaliyle (`wallMaterial`, `iceMaterial`) çizilir. | Hangi hücrelerin duvar/buz olduğu ve buz çözülme sayacı. |
| **Statik `Blocker` & Anahtar (`tKey`)** | **Ağaç / Yapı / `SubBox16`** | Çok-hücreli `VoxelPrefab` / `SubBox16` şekil tanımı + instanced çizim + `overlay` raycast doluluk bitmask'i motordan gelir. | Tüm kutunun ortak `HP`'si (`HitPointsMetrics`) ve renk eşleme/anahtar kilit kuralı. |
| **Kapı (`Gate`), Yılan (`Snake`), `ScrewBox`** | **Piston / Vagon / Tekne / Mob Rig** | `.glb` parçalarıyla sürekli (`float`) kepenk/yol animasyonu yapan nesneler chunk hücrelerine gömülmez (akıcı animasyon ve sıfır-remesh için); modüler `InstancedMesh` matris güncellemesi + dinamik `overlay` doluluk maskesini paylaşır. | `RetractionPath`, küçülme/açılma sırası, vida kuralları ve hedef `HP`. |

---

## 3. `/Users/obenkucuk/dev/cube` İçin Gerekli Kod Değişiklikleri Haritası

`cube` projesini yeni bağımsız `voxel_engine` + `voxel_scene` paketlerine geçirirken yalnızca aşağıdaki noktalarda planlı ve izole kod değişiklikleri gerekir:

| Bileşen | Etkilenen `cube` Dosyaları | Değişiklik Sebebi ve Nasıl Aşılacağı |
| :--- | :--- | :--- |
| **1. İmport Yolu Taşıması** | `lib/game/**`, `lib/level/**`, `lib/scene/**`, `lib/voxel_editor/**`, `tool/*.dart` | `import '.../voxel/core/...'` vb. yollar `package:voxel_engine/...` ve `package:voxel_scene/...` importlarına çevrilecek. Toplu ve mekanik bir yeniden adlandırmadır. |
| **2. `lib/voxel/game/` Katmanının Yerinde Kalması** | `lib/voxel/game/contracts/*`, `lib/voxel/game/geometry/*`, `lib/voxel/game/codec/vox_level_reader.dart` | Bunlar `cube` oyununun `screw_box`, `ice_cover`, `retraction`, `voxel_flight`, `face_hint` ve `CUBE` `.vox` kontratlarıdır. `voxel_engine`'e taşınmaz; `cube` içinde `lib/game/voxel/` altına alınır. |
| **3. `VoxelDocument` + `package:listen` (`^1.0.1`) Geçişi** | [voxel_document.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/core/voxel_document.dart), `lib/voxel_editor/ui/**`, `lib/scene/voxel_scene_view.dart` | Pure-Dart `voxel_engine` içinde `package:flutter/foundation.dart` yasaktır; `VoxelDocument`, Dart'ın resmi pure-Dart **`package:listen`** `ChangeNotifier`'ını miras alacaktır.<br>• `addListener`/`removeListener` kullanan oyun ve sahne sınıfları **hiç değişmez**.<br>• Ancak Flutter `ListenableBuilder` / `ValueListenableBuilder` widget'ları Flutter SDK'sındaki `foundation.Listenable` arayüzünü istediği için (nominal tip farkı), `voxel_scene` içinde sıfır-maliyetli `document.asFlutterListenable` adaptörü sağlanacaktır; editör widget'larında yalnızca burası bağlanır. |
| **4. Sınırlı Tahta (`VoxelModel`) vs Sonsuz Dünya (`VoxelWorldGrid`)** | [voxel_model.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/core/voxel_model.dart), `lib/game/logic/board/**` | `cube` sınırlı `width × height × depth` tahtaya, `0xAARRGGBB` hücre rengine ve `durabilityOverrides` haritasına ([voxel_model.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/core/voxel_model.dart#L145-L188)) ihtiyaç duyar. `voxel_engine` içinde ortak `VoxelGridReader` ve `VoxelChunk` çekirdeği üzerinde **iki ayrı ön yüz** sunulur: `VoxelModel` (`cube` tahtası için, tam API uyumlu) ve `VoxelWorldGrid` (sonsuz akışlı sandbox dünyası için). `GameBoard` ve `LevelSaveCodec` değişmeden çalışır. |
| **5. `squadron` ve `1–2` Shard Sabitlemesinin Korunması** | [voxel_worker_pool.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/worker/voxel_worker_pool.dart), [voxel_worker_service.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/worker/voxel_worker_service.dart) | **`package:squadron` (`^7.4.5`) pure-Dart olduğu için korunur.** `cube` için `VoxelWorkerPool.board(workerCount: 2)` profili mevcut **Shard 0 (`scanVisibility` delta aynası) + Shard 1 (sabitlenmiş canlı remesh / `_RegionMeshCache` + chunk delta önbelleği)** davranışını **%100 aynı** tutar; işler farklı worker'lar arasında gezmez ve cache thrashing oluşmaz. Sadece `visibilityScan` komutu `cube` eklenti operasyonu olarak ayrılır; `compile_voxel_worker.dart` kırılmaz. |
| **6. 12-Byte Shader (`VoxelFaces`) Genişletmesi** | [voxel_faces.vert](file:///Users/obenkucuk/dev/cube/shaders/voxel_faces.vert), [voxel_geometry.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/rendering/voxel_geometry.dart) | Yeni `VoxelFaces` shader'ı aynı 12-byte (`3×uint32`) kaydı içine **4×2-bit AO + Sky/Block Light + quadFlip** bitlerini ekleyecektir. `cube` sahnelerinde varsayılan `ao = 3 (1.0)` ve `sky = 15 (1.0)` üretildiğinde mevcut `PreprocessedMaterial` (`core_fraction`, `rounded_surface`, `filler_color`) ile **piksel farkı olmadan** aynı görünümü verir. |
| **7. `flutter_scene` (`0.24.6`) & FVM (`3.50.0`) Hizalaması** | [hook/build.dart](file:///Users/obenkucuk/dev/cube/hook/build.dart), [pubspec.yaml](file:///Users/obenkucuk/dev/cube/pubspec.yaml) | Her iki proje **FVM Flutter `3.50.0` (Dart `3.14.0`)** ve **`flutter_scene: 0.24.6`** üzerinde hizalanır. Tek merkez `/Users/obenkucuk/dev/voxel` olacak; Faz 0–5 boyunca `cube` dokunulmaz, Faz 6'da `cube/pubspec.yaml` içinden `path: ../voxel/packages/voxel_engine` ve `path: ../voxel/packages/voxel_scene` bağlanıp `cube/lib/voxel/{core,codec,meshing,rendering,shape,spatial,worker}` kopyaları kaldırılır. |

---

## 4. `cube` İçin Kazanım Özeti

Bu birleşim tamamlandığında `cube` projesi de ek bir maliyet ödemeden şu iyileştirmeleri kazanır:
- `flutter/foundation` bağımlılığından arınmış (`package:listen` + `package:squadron` ile hem Native hem Web uyumlu), saf `dart test` ile test edilebilen temiz bir `voxel_engine` paketi.
- İstenirse gelecekte `cube` içinde de kullanılabilecek gökyüzü/blok ışığı ve köşe AO desteği (aynı 12-byte GPU bütçesi içinde).
- Tek yerden bakımı yapılan paylaşımlı `QuarantinedBufferPool`, greedy mesher, `VoxelVisibility` ve raycast çekirdeği.

---

## 5. Uygulama ve Doğrulama Özeti (Faz 6 — Tamamlandı)

Faz 6 geçişi `/Users/obenkucuk/dev/cube` üzerinde tamamlanmış ve doğrulanmıştır:

- **Bağımlılık Geçişi:** `/Users/obenkucuk/dev/cube/pubspec.yaml` dosyasında `flutter_scene: 0.24.6` sabitlendi ve `../voxel/packages/voxel_engine` ile `../voxel/packages/voxel_scene` (`path:`) paketleri bağlandı.
- **Temizlik & Oyun Sınırı:** Çift kopya `/Users/obenkucuk/dev/cube/lib/voxel/{core,codec,meshing,rendering,shape,spatial,worker}` klasörleri silindi ve oyuna özgü katman `lib/board/{codec,contracts,geometry}` altına taşınarak `cube/lib/voxel/` tamamen kaldırıldı (blocker, anahtar, kapı, yılan, screw_box, duvar/buz oyun kuralları `cube` içinde kaldı).
- **Endüstri-Standardı Motor Yapıtaşları (`voxel_engine`) & `cube` Nesne Dönüşümü:**
  - `VoxelFrustum`: `voxel_engine` kamera/gölge frustum sınıfı ayrıldı ve 22 dosyadaki `hide VoxelVisibility` kalıntıları tamamen kaldırıldı.
  - **Duvarlar (`VoxelMaskGrid` + 32-bit Binary Greedy Mesher + `12-byte` `VoxelFaces`):** `BoardWalls`, `voxel_wall_geometry.dart` ve `VoxelWallRenderer`; `Set<VoxelCell>` ve CPU `Float32List` (`MeshGeometry.fromArrays`) yerine `16³` bitmask + `4³` alt-chunk atlamalı `VoxelMaskGrid`, `meshMaskRegions` (`12-byte` instanced quad) ve hiyerarşik `raycast` üzerine taşındı.
  - **Engeller, Buz, Anahtar & Dolgular (`VoxelAnalyticalShape` + `VoxelShapeBvh` + GPU Instancing):** `BlockerSurface` içindeki CPU üçgen dizileri (`positions`/`normals`/`indices`/`_triangles`) ve Möller–Trumbore taramaları silinerek 26 düzlemli konveks pah / birleşik `boxes` / analitik `backingCap` ve düz `Float64List`/`Int32List` `VoxelShapeBvh`'a geçildi; `VoxelBlockers` tüm `MeshGeometry.fromArrays` çağrıları kaldırılarak paylaşımlı `CuboidGeometry(1)` `InstancedMesh` (Buz, keskin kutular, box joints) ve `12-byte` `VoxelGeometry` (`VoxelRounded`, `VoxelFaces`, `backingCaps`) üzerine alındı.
- **Platform Shader & `Listenable` Uyumu:**
  - `VoxelGeometry._load()` (`voxel_scene`), önce `gpu.resolveShaderBundleKey('voxel')` ile `cube`'ün `hook/build.dart` üretimi platform shader bundle'ını yükler, yoksa paketteki `packages/voxel_scene/assets/shaders/voxel.shaderbundle` yedeğine düşer.
  - Pure-Dart `package:listen` tabanlı `VoxelDocument`, `editor_model_summary.dart` içinde `Expando`-önbellekli `document.asFlutterListenable` adaptörüyle bağlandı.
- **Doğrulama & Performans Ölçümleri (`FVM Flutter 3.50.0` / `Dart 3.14.0`):**
  - `fvm flutter analyze lib` (`/Users/obenkucuk/dev/cube`): **No issues found!**
  - `fvm dart run tool/compile_campaign_levels.dart --check`: **30 / 30 kampanya bölümü** bit-seviyesinde doğrulandı (`35.8 KB total`).
  - `fvm flutter test test/voxel test/voxel_editor test/scene test/game/blocker_core_test.dart test/game/board_covers_test.dart test/game/board_retractions_test.dart test/game/board_wall_validation_test.dart`: **2207 / 2207 geçti** (`~2` mevcut skip).
  - `object_wall_architecture_perf_test.dart`: Duvar mesh GPU belleği **`9.00×` küçüldü** (`766 KB → 85 KB`), CPU greedy meshing **`1.73–2.77×`** ve `4³` bitmask raycast **`1.49–2.19×`** hızlandı; analitik blocker yüzey kurulumu **`8.14–9.00×`** ve analitik ışın kesişimi **`8.58–12.35×`** hızlandı.
