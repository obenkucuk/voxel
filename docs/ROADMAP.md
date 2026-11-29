# `voxel_engine` & `voxel_scene` Geliştirme ve Benchmark Yol Haritası

Bu belge; `/Users/obenkucuk/dev/cube/lib/voxel` altyapısını temel alarak pure-Dart bir **`voxel_engine`** ve GPU-instanced **`voxel_scene`** geliştirme, bunları **`fluttely/voxel_game`** örnek oyununa minimum kod dönüşümüyle bağlayıp performans farkını ölçme ve sonunda `/Users/obenkucuk/dev/cube` ile birleştirme planını tanımlar.

İlgili destekleyici belgeler:
- Araştırma ve en iyi pratikler: [VOXEL_BEST_PRACTICES_RESEARCH.md](file:///Users/obenkucuk/dev/voxel/docs/VOXEL_BEST_PRACTICES_RESEARCH.md)
- `cube` uyumluluk ve etki raporu: [CUBE_COMPATIBILITY_REPORT.md](file:///Users/obenkucuk/dev/voxel/docs/CUBE_COMPATIBILITY_REPORT.md)

---

## 1. Hedef Mimari

```mermaid
flowchart TB
  subgraph PureDart ["package:voxel_engine (Pure Dart — Sifir Flutter Bagimliligi)"]
    Core["core\n16x16x16 VoxelChunk, VoxelWorldGrid (Toroidal O(1)),\nVoxelModel, VoxelBlockTable, VoxelDocument (listen)"]
    Shape["shape\nBirlesik VoxelShape: FullCube, RoundedCube,\nLiquid, SubBox16, Cross"]
    Mesh["meshing\n32-bit Bitwise Greedy Mesher, 384-Duzlem Cache,\n15-bit VisibilitySet, Yuzey-Kabugu Isik BFS, 12B Quad Writer"]
    Spatial["spatial\n4x4x4 Bitmask Raycast, VoxelShapeRaycast,\nVoxelBody AABB Fizik, Batched LiquidFlow"]
    Stream["streaming\nSquadron Worker Pool (Board 1..2 Pinned /\nStreaming Spatial-Pinned), ChunkStreamer"]
    Gen["worldgen\n2D Kolon Onbellegi, 4x4x4 Trilinear Magara,\n.vox / VoxelPrefab Agac & Yapilar"]
    Codec["codec\n.vox Reader/Writer, VXC1 v2/v3, VOX1, EditDeltaCodec"]

    Mesh --> Core
    Mesh --> Shape
    Spatial --> Core
    Spatial --> Shape
    Stream --> Core
    Stream --> Mesh
    Gen --> Core
    Gen --> Codec
    Codec --> Core
  end

  subgraph Render ["package:voxel_scene (flutter_scene / Flutter GPU)"]
    Scene["SharedVoxelTemplates, QuarantinedBufferPool,\nExpando UniformSlot Cache, VoxelVisibility,\nRegion LOD, TerrainMaterial & Shader Bundle"]
  end

  subgraph Apps ["Tuketiciler"]
    Fluttely["fluttely/voxel_game Ornegi & Benchmark\n(orbit, fly, mobs, --edits)"]
    CubeGame["/Users/obenkucuk/dev/cube\n(Sifir Bolum Verisi Degisikligi)"]
  end

  Scene --> Core
  Scene --> Mesh
  Scene --> Shape
  Scene --> Spatial
  Fluttely --> PureDart
  Fluttely --> Render
  CubeGame --> PureDart
  CubeGame --> Render
```

---

## 2. Tespit Edilen Teknik Engeller, Sebepleri ve Çözümleri

| # | Engel | Kök Sebep (`cube/lib/voxel` veya `fluttely`) | Çözüm Yolu |
| :--- | :--- | :--- | :--- |
| **1** | **Engine + Renderer iç içe** | `cube/lib/voxel/rendering/*` içinde `dart:ui`, `flutter/foundation.dart`, `flutter_scene` importları var. | İki paket ayrımı: `voxel_engine` (Pure Dart, `dart test` uyumlu) ve `voxel_scene` (`flutter_scene`). |
| **2** | **`VoxelDocument` Flutter sızıntısı** | [voxel_document.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/core/voxel_document.dart#L5) `ChangeNotifier` için `flutter/foundation.dart` kullanıyor. | `package:listen` (`^1.0.1`) pure-Dart `ChangeNotifier` kullanılacak; `voxel_scene` içinde Flutter widget'ları için `asFlutterListenable` adaptörü verilecek. |
| **3** | **Worker profili ve önbellek sabitlemesi (Shard Pinning)** | [voxel_worker_pool.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/worker/voxel_worker_pool.dart#L61-L64) `cube`'da delta chunk ve `_RegionMeshCache` kaybını (worker'lar arası gezme sorununu) önlemek için `workerCount = 1..2` ile kilitli. | **`package:squadron` korunacak.** İki açık profil sunulacak: `VoxelWorkerPool.board(workerCount: 1..2)` (`cube`'un Shard 0 scan + Shard 1 sabit remesh davranışı **birebir korunur**) ve `VoxelWorkerPool.streaming` (durumsuz `worldgen` çoklu shard'a dağılır, durumlu `mesh` ise **kesin uzaysal shard sabitlemesi** ile asla worker değiştirmez). |
| **4** | **`cube` bulmaca kontratları** | `lib/voxel/game/*` (`screw_box`, `ice_cover`, `retraction`), `durabilityOverrides` oyun-özel. | `lib/voxel/game/*` `cube` içinde kalır; `VoxelModel` sınırlı tahta API'sini korurken sonsuz dünya `VoxelWorldGrid` üzerinden sunulur. |
| **5** | **Pozitif/sınırlı koordinat varsayımı** | [voxel_model.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/core/voxel_model.dart#L13-L25) `cx < 0` reddeder ve sabit `width/height/depth` ister. | İşaretli 51-bit `_PackedChunkKey` (`±1M` eksen ofseti) + oyuncu etrafında **toroidal `O(1)` halka tamponu** (`(cx & mask) << shift \| (cz & mask)`). |
| **6** | **Renk hücresi vs `BlockId` + `16³` alt-chunk** | `cube` doğrudan 32-bit ARGB tutuyor; `fluttely` ise `Uint8List(32768)` sabit kolon tutuyor. | `16³` çok-modlu `VoxelChunk` (`empty`, `uniform`, `sparse`, `palette`): 128 yükseklik = 8 adet `16³` alt-chunk. Gökyüzü 0 B, saf taş 4 B + `isFullyOccluded` O(1) atlama. |
| **7** | **12-Byte Instanced Quad içinde AO + Işık + Su** | Mevcut [voxel_mesher_writer.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/meshing/voxel_mesher_writer.dart#L49-L57) `face_record` yalnızca `(pos+face, extents, rgb)` taşıyor; `fluttely` AO, sky/block light ve su içeriyor. | 96-bit (`3 × uint32` = **12 B/quad**) kaydı bit-packing ile genişletilecek (aşağıdaki §2.1 tablosuna bakınız). GPU instancing ve 12 B/quad boyutu **bozulmayacak**. |
| **8** | **Tam hacim ışık ve culling maliyeti** | `fluttely` her mesh'te 294K hücrede ışık BFS koşuyor ve mağara occlusion culling yapmıyor. | `16³` alt-chunk ışık hacmi + sütun heightmap + yalnızca sınır dalgası BFS; mesher çıkışında **15-bit `VisibilitySet`** (Tommaso Checchi mağara culling). |
| **9** | **Adil minimum-kod A/B karşılaştırması** | `fluttely` `VoxelGameSpec` üst katmanı (`mobs`, `UI`, `benchmark.dart`) ile sıkı bağlı ve `flutter_scene: 0.23.0` pinliyor. | `VoxelGameSpec`, `benchmark.dart` ve `Seed 2024` oyun mantığına dokunmadan alttaki `ChunkStreamer`/`ChunkWorkerPool`/`VoxelChunkView` katmanını drop-in değiştirme; aynı Flutter/engine sürümünde `--compare`. |

### 2.1 Genişletilmiş 12-Byte (`uvec3`) Instanced Quad Kayıt Düzeni

Tüm katı, sıvı, şeffaf ve `SubBox16` yüzeyler GPU'ya quad başına **yalnızca 12 byte (`3 × uint32`)** olarak gider; vertex shader paylaşımlı 4-köşe şablonunu (`corner_code = 0..3`) bu kayıttan genişletir:

| Word | Bit Aralığı | Alan | Açıklama |
| :--- | :--- | :--- | :--- |
| **Word 0** (`32b`) | `0..5` (6b) | `x` | Bölge içi X başlangıcı (`0..32`, alt-blokta `0..64` / `SubBox16`) |
| | `6..11` (6b) | `y` | Bölge içi Y başlangıcı (`0..32`) |
| | `12..17` (6b) | `z` | Bölge içi Z başlangıcı (`0..32`) |
| | `18..23` (6b) | `du - 1` | U ekseni greedy genişliği (`1..32` veya `1..64`) |
| | `24..29` (6b) | `dv - 1` | V ekseni greedy yüksekliği (`1..32` veya `1..64`) |
| | `30` (1b) | `lowered` | Sıvı üst yüzeyi alçaltılmış mı (`0.875`) |
| | `31` (1b) | `subScale` | `0`: tam hücre (`1m`), `1`: `1/16m` `SubBox16` alt-birim koordinatı |
| **Word 1** (`32b`) | `0..2` (3b) | `face` | Yüz yönü (`0..5`: `+Y, -Y, +X, -X, +Z, -Z`) |
| | `3..6` (4b) | `skyLight` | Gökyüzü ışığı (`0..15`) |
| | `7..10` (4b) | `blockLight` | Blok/meşale ışığı (`0..15`) |
| | `11..18` (8b) | `ao0..ao3` | 4 köşe için `2-bit` Ambient Occlusion (`0..3`) |
| | `19` (1b) | `quadFlip` | Anizotropik AO için diyagonal çevirme (`ao0 + ao2 < ao1 + ao3`) |
| | `20..23` (4b) | `surfaceFlags` | `glow`, `liquid`, `cutout`, `applyVoxelTint` |
| | `24..31` (8b) | — | Rezerve (ileride normal/eğimli su köşe delta verisi için) |
| **Word 2** (`32b`) | `0..23` (24b) | `RGB` | Doğrusal veya sRGB blok rengi (`8-bit × 3`) |
| | `24..31` (8b) | `alpha` | Opaklık (`0..255`, sıvı ve camlar için) |

*Not:* Vertex buffer'da `uint32x3` (veya mevcut `float32x3` kısıtlı backend'lerde 24-bit güvenli tam sayı paketleme) kullanılacaktır. GLES 3.0 / Metal / Vulkan uyumu `terrain.vert` örneğindeki gibi `uvec3` ile doğrudan doğrulanacaktır.

---

## 3. Faz Faz Uygulama Yol Haritası

### Faz 0 — Çalışma Alanı Kurulumu ve Stok `fluttely` Baseline Ölçümü — ✅ Tamamlandı
- **FVM Flutter `3.50.0` (Dart `3.14.0`)** ve **`flutter_scene: 0.24.6`** ile çalışma alanını kur; `fluttely/voxel_game` reposunu `/Users/obenkucuk/dev/voxel/reference/voxel_game` altına klonla ve `0.24.6` üzerinde derleyerek `packages/voxel_game/example/lib/benchmark.dart` (`orbit:6`, `orbit:12`, `fly:6`, `fly:12`, `mobs:6`, `--edits`) senaryolarının stok JSONL metriklerini `docs/perf/baseline_fluttely.jsonl` altına kaydet.

### Faz 1 — Pure Dart `voxel_engine` Çekirdeği (`core`, `shape`, `spatial`, `codec`) — ✅ Tamamlandı
- `/Users/obenkucuk/dev/voxel/packages/voxel_engine` paketini oluştur (`pubspec.yaml` içinde **sıfır Flutter bağımlılığı**, yalnızca `listen: ^1.0.1`, `squadron: ^7.4.5`, `vector_math`, `collection`, `meta`, `archive`, `crypto`).
- `architecture_test.dart` ekleyerek alt-modül bağımlılık kurallarını otomatik doğrula.
- `16³` çok-modlu `VoxelChunk` (`empty`/`uniform`/`sparse`/`palette`/`direct` + `VoxelChunkOccupancy`), işaretli `_PackedChunkKey` + toroidal `O(1)` `VoxelWorldGrid`, `VoxelModel` (`cube` uyumlu), `package:listen` tabanlı `VoxelDocument`, birleşik `VoxelShape` (`FullCube`, `RoundedCube`, `Liquid`, `SubBox16`, `Cross`), 4×4×4 bitmask raycast, `VoxelBody` AABB fiziği ve tüm `codec` katmanını (`VoxReader`, `VXC1`, `VOX1`) taşı ve `dart test` ile doğrula.

### Faz 2 — Bitwise Greedy Mesher v2, Işıklandırma, Mağara Culling ve Streaming — ✅ Tamamlandı
- `32³` bölge (`8` adet `16³` alt-chunk veya kolon içi 2×`16³`) üzerinde çalışan 32-bit bitwise greedy mesher'ı `BlockId` + `Sky/Block Light` + `4×2b AO` + `SubBox16` + `Liquid` + 12-byte `uvec3` çıktısı verecek şekilde genişlet.
- `VoxelMesher` 384-düzlem artımlı önbelleğini ve `15-bit VisibilitySet` (Tommaso Checchi mağara/katman ayıklama) hesabını ekle.
- `16³` alt-chunk tabanlı hızlı yüzey-kabuğu ışık yayılımını (`Uniform(0/15)` + `NibbleArray`) yaz; `fluttely` çıktılarıyla doğruluk testleri ekle.
- `Squadron` tabanlı çift-profilli `VoxelWorkerPool` (`board`: `1..2` sabit shard; `streaming`: durumsuz `worldgen` + uzaysal-sabitlenmiş `mesh` shard'ları, sıfır worker gezmesi) ve `ChunkStreamer`'ı kur.

### Faz 3 — `voxel_scene` (`12-Byte` Instanced GPU Renderer & Shader Bundle — `flutter_scene: 0.24.6`) — ✅ Tamamlandı
- `/Users/obenkucuk/dev/voxel/packages/voxel_scene` paketini (`flutter_scene: 0.24.6`, `FVM 3.50.0`) oluştur.
- `SharedVoxelTemplates` + `QuarantinedBufferPool` + `Expando` `UniformSlot` önbelleğini, `VoxelVisibility` (kamera + güneş-gölge frustum culling) ve ekran-piksel LOD yöneticisini taşı.
- `voxel_faces_lit.vert` / `terrain.frag` shader bundle'ını 12-byte (`uvec3`) instanced kayıtları (`ao0..ao3`, `quadFlip`, `sky/block light`, `VoxelTint`, `depthOnlyVertex` shadow pass) çözecek şekilde yaz ve derle.

### Faz 4 — Drop-in Entegrasyon ve Kademe-1 A/B Benchmark (Saf Motor + Render Farkı) — ✅ Tamamlandı
- `fluttely` örnek oyununu (`Seed 2024`, aynı `WorldGenSpec` blok çıktıları, aynı moblar ve `benchmark.dart` kamerası) **oyun/worldgen mantığını değiştirmeden** yalnızca bizim `voxel_engine` + `voxel_scene` katmanımıza bağla.
- `tool/run_benchmark.dart --compare` ile Kademe-1 A/B ölçümünü al ve her metriği raporla.

### Faz 5 — Yeni Nesil `worldgen` & Sıvı/Prefab Optimizasyonu (Kademe-2 A/B Benchmark) — ✅ Tamamlandı
- `worldgen` içine **2D kolon önbelleği**, **`4×4×4` trilinear mağara gürültüsü**, **flood-fill'siz `.vox` / `VoxelPrefab` ağaç ve yapılar**, `uniform` `16³` alt-chunk yazımı ve **eğimli + toplu `LiquidFlow`** ekle.
- Kademe-2 A/B benchmark'ı çalıştır (`fillMs` ve `fly` senaryosu farkını ölç).

### Faz 6 — `/Users/obenkucuk/dev/cube` Ortak Paket Geçişi — ✅ Tamamlandı
- `cube` projesinin `pubspec.yaml` dosyasına `path: ../voxel/packages/voxel_engine` ve `path: ../voxel/packages/voxel_scene` (`flutter_scene: 0.24.6`) bağla; eski kopya `lib/voxel/{core,codec,meshing,rendering,shape,spatial,worker}` klasörlerini sil (`lib/voxel/game/` oyun kuralları — blocker, anahtar, kapı, yılan, screw_box — `cube` içinde kalarak).
- `cube` testlerini, `compile_campaign_levels.dart --check` doğrulamasını ve yuvarlatılmış küp (`rounded`) görsel/performans testlerini `fvm flutter` (`3.50.0`) ile çalıştır.

---

## 4. Onaylanan Mimari Kararlar

1. **Çalışma Alanı Düzeni:** `/Users/obenkucuk/dev/voxel` tek merkez pub workspace olacak (`packages/voxel_engine`, `packages/voxel_scene`), `fluttely/voxel_game` kıyaslama referansı ise `/Users/obenkucuk/dev/voxel/reference/voxel_game` altında tutulacak.
2. **Araç Zinciri ve Bağımlılıklar:** `FVM Flutter 3.50.0` (`Dart 3.14.0`), `flutter_scene: 0.24.6`, `listen: ^1.0.1` ve `squadron: ^7.4.5` (`cube` için `1..2` shard pinning korunur, açık dünya `streaming` için sıfır worker-atlamalı uzaysal shard pinning uygulanır).
3. **İki Kademeli Benchmark:** Faz 4'te aynı `Seed 2024` dünyasında saf motor/render farkı (Kademe-1), Faz 5'te yeni `worldgen` + `.vox`/`VoxelPrefab` + eğimli su ile tam mimari farkı (Kademe-2) ölçülecek.
4. **Tek Kaynak & `cube` Nesneleri:** Faz 0–5 boyunca `cube` değişmeyecek; Faz 6'da buradaki paketlere geçecek ve `Duvar`/`Buz`/`Blocker`/`Anahtar`/`Kapı`/`Yılan` nesneleri 3-katmanlı ortak motor mekanizmalarına bağlanacak.

---

## 5. Tamamlanan Uygulama ve Ölçülen A/B Benchmark Sonuçları (`Apple M3 Pro · 1600×900 @2.0x · 120.0 Hz` Release)

Tüm fazlar (`Faz 0 – Faz 6`) tamamlanmıştır. Ayrıntılı tam metrik tabloları ve ham JSONL çıktıları:
- Kademe-1 A/B raporu: [kademe1_comparison.md](file:///Users/obenkucuk/dev/voxel/docs/perf/kademe1_comparison.md)
- Kademe-2 A/B raporu: [kademe2_comparison.md](file:///Users/obenkucuk/dev/voxel/docs/perf/kademe2_comparison.md)
- Ham veriler: [baseline_fluttely.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/baseline_fluttely.jsonl), [candidate_kademe1.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/candidate_kademe1.jsonl), [candidate_kademe2.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/candidate_kademe2.jsonl)

| Senaryo | Metrik | Stok `fluttely` | Kademe-1 (Drop-in) | Kademe-2 (Worldgen+Prefab+4×4) | Stok → Kademe-2 |
|:--|:--|--:|--:|--:|--:|
| **İlk soğuk açılış `orbit:6`** | İlk dolum (`fillMs`) | `1611 ms` | `952 ms` | **`367 ms`** | **4.39× daha hızlı** |
| **`orbit:12`** | FPS | `108.5 ±10.1` | `121.0 ±0.00` | **`121.0 ±0.13`** | **+12% (120 Hz kilit)** |
| | Dünya dolum (`fill ms`) | `873 ms` | `798 ms` | **`660 ms`** | **-24%** |
| | `UI p50 / p99` | `1.39 / 1.86 ms` | `1.48 / 2.04 ms` | **`0.95 / 1.32 ms`** | **-32% / -29%** |
| | `encode p50` | `1.29 ms` | `1.38 ms` | **`0.83 ms`** | **-36%** |
| | `RSS MB` | `428 MB` | `373 MB` | **`376 MB`** | **-12%** |
| **`fly:12`** | Hitch sayısı | `5` | `2` | **`0`** | **-100% (sıfır takılma)** |
| | `UI p99` | `3.35 ms` | `2.04 ms` | **`1.74 ms`** | **-48%** |
| | `sim p99` | `1.92 ms` | `0.34 ms` | **`0.58 ms`** | **-70%** |
| | `encode p50` | `1.19 ms` | `1.21 ms` | **`0.84 ms`** | **-29%** |
| | `GPU latency p99` | `8.68 ms` | `8.43 ms` | **`7.43 ms`** | **-14%** |
| | `fill ms` | `829 ms` | `762 ms` | **`645 ms`** | **-22%** |
| | `RSS MB` | `472 MB` | `388 MB` | **`389 MB`** | **-18%** |
| **`fly:6`** | `UI p99` | `2.57 ms` | `1.44 ms` | **`1.24 ms`** | **-52%** |
| | `sim p99` | `1.74 ms` | `0.23 ms` | **`0.34 ms`** | **-80%** |
| | `fill ms` | `273 ms` | `274 ms` | **`220 ms`** | **-19%** |
| **`orbit:6`** | `fill ms` | `305 ms` | `291 ms` | **`220 ms`** | **-28%** |
| | `UI p99` | `1.28 ms` | `1.20 ms` | **`0.99 ms`** | **-23%** |
| | `encode p50` | `0.75 ms` | `0.74 ms` | **`0.57 ms`** | **-24%** |

### Doğrulama Özeti
- **`packages/voxel_engine` (`fvm dart test`):** **167 / 167** test geçti (sıfır Flutter/UI importu `architecture_test.dart` ile doğrulandı; `VoxelFrustum`, `VoxelMaskGrid`, `VoxelAnalyticalShape` ve `VoxelShapeBvh` testleri dahil).
- **`packages/voxel_scene` (`fvm flutter test` & `fvm flutter analyze packages`):** **5 / 5** test geçti, analyzer **0 sorun**.
- **`reference/voxel_game` (`fvm flutter test`):** **477 / 477** test geçti (oyun/dünya kodunda 0 satır dönüşümle).
- **`/Users/obenkucuk/dev/cube`:** `fvm flutter analyze lib` **0 sorun**, `tool/compile_campaign_levels.dart --check` **30 / 30 kampanya bölümü** bit-seviyesinde doğrulandı, `test/voxel` + `test/voxel_editor` + `test/scene` + temel `test/game/*` (**2207 / 2207**, 2 mevcut atlanmış test) geçti; `cube/lib/voxel/` tamamen silinip `lib/board/` + `VoxelMaskGrid` + `VoxelAnalyticalShape` + `12-byte`/`InstancedMesh` mimarisine geçildi (**9.00×** daha küçük duvar GPU belleği, **8.14–12.35×** daha hızlı analitik blocker kurulum/raycast).
