# Voxel Motorları Araştırması ve En İyi Pratikler (Best Practices)

Bu rapor; Rust, C++, Java ve Zig ekosistemlerindeki en hızlı ve yüksek kod kalitesine sahip açık kaynaklı voxel motorlarının (`binary-greedy-meshing`, `Sodium`, `Starlight`, `Veloren`, `Luanti`, `Cubyz`, `Avoyd`) mimari kararlarını inceleyerek `fluttely/voxel_game` ile karşılaştırır ve yeni pure-Dart `voxel_engine` + `voxel_scene` mimarisinin teknik temelini tanımlar.

---

## 1. Voxel Formatları: Yazarlama (Offline) vs Çalışma Zamanı (Runtime)

Yüksek performanslı voxel motorları **disk/yazarlama formatı** ile **çalışma zamanı (runtime) bellek formatını** kesin çizgilerle ayırır.

### 1.1 Offline / Disk Formatları

| Format | Yapı ve Amaç | Güçlü Yönler | Neden Doğrudan Runtime Grid Değildir? |
| :--- | :--- | :--- | :--- |
| **MagicaVoxel `.vox`** | RIFF benzeri chunk yapısı (`SIZE`, `XYZI`, `RGBA`, `nTRN`, `nGRP`, `nSHP`). Seyrek `(x, y, z, colorIndex)` listesi tutar. | Sanatçı araçlarıyla (MagicaVoxel) doğrudan üretim, düşük dosya boyutu, ağaç/yapı prefab'ları için ideal. | `O(1)` komşuluk sorgusu yoktur; her hücreye erişmek için tarama veya ayrıştırma gerekir. |
| **Minecraft Anvil (`.mca`)** | 32×32 chunk bölgesi, 16³ `Section` paletleri + bit-paketli `long[]` veri dizileri, zlib/lz4 sıkıştırma. | Rastgele erişimli bölge dosyası, 16³ palet ile esnek `BlockState` desteği. | Disk serileştirme formatıdır; runtime'da bellek-hizalı doğrudan dizilere çözülür. |
| **Luanti `MapBlock` (SQLite + Zstd)** | 16³ düğüm bloğu: `param0` (16-bit content ID), `param1` (8-bit ışık), `param2` (8-bit durum/yön/sıvı seviyesi). | Tek hücrede hem blok kimliği hem ışık hem dinamik durum (sıvı/rotasyon) taşır. | Ağ/veritabanı serileştirmesi içerir. |
| **`cube` (`VXC1 v3` & `VOX1`)** | Derlenmiş 16³ alt-chunk paketleri (`uniform`, `sparse`, `palette`) + SHA-256 parmak izi + `LevelDefinition` metaverisi. | Sıfır ayrıştırma sürprizi, host-endian uyumlu, doğrudan runtime `VoxelChunk` modlarına birebir oturur. | Sınırlı oyun tahtaları ve kayıtlar için özelleştirilmiştir. |

### 1.2 Runtime Bellek Formatları Karşılaştırması

| Yaklaşım | Örnek Motorlar | Bellek Ayak İzi (16×128×16 kolon) | Erişim & Meshing Karakteristiği |
| :--- | :--- | :--- | :--- |
| **Monolitik Kolon Dizisi (`Uint8List(32768)`)** | `fluttely/voxel_engine` | Sabit **32 KB / kolon** (gökyüzü ve yeraltı dahil). | Basit indeksleme ama boş hava ve tek renkli taş katmanları için tam bellek ve tam tarama maliyeti; 256 üstü `BlockState` ve 3B frustum/LOD desteklemez. |
| **16³ Kübik Paletli Alt-Chunk (`PalettedContainer`)** | **Sodium / Minecraft, Veloren `Chonk`, `cube` `VoxelChunk`** | Gökyüzü: **0 B (`Empty`)** · Derin taş: **4 B (`Uniform`)** · Yüzey: **1–4 KB (`Sparse`/`Palette`)**. | `isFullySolid` / `isEmpty` ile mesher ve raycast `O(1)`'de alt-chunk atlar; lokal palet sayesinde global blok durumu 256'yı geçse bile 2/4/8-bit indekslerle sıkışık kalır. |
| **SVO / Sparse Voxel DAG** | `enkisoftware/Avoyd` | Çok yüksek sıkıştırma (tekrarlayan alt-ağaç paylaşımı). | Statik dev dünyalar ve raytracing için mükemmel; dinamik blok kırma/koyma ve AABB çarpışmasında ağaç güncelleme maliyeti yüksektir. |

**Sonuç:** Etkileşimli oyunlar için altın standart **16³ Kübik Paletli Alt-Chunk (`PalettedContainer`) + 1-bit Hiyerarşik Occupancy Bitmask (`512 B` hücre + `8 B` 4×4×4 kaba maske)** yapısıdır. `cube` kod tabanındaki [voxel_chunk.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/core/voxel_chunk.dart) bu mimariyi hâlihazırda uygulamaktadır.

---

## 2. Diğer Dillerdeki Referans Voxel Motorları ve Mimari Dersler

| Proje / Dil | Çekirdek Yenilik | `fluttely/voxel_game` Durumu | Bizim Yeni Motordaki Karşılığı |
| :--- | :--- | :--- | :--- |
| **`cgerikj/binary-greedy-meshing` (C / Rust)** & **`bonsairobo/block-mesh-rs`** | `32³` veya `62³` (+1 halo) hacmi 3 eksende `uint32`/`uint64` bit satırlarına yatırıp `col & ~(col >> 1)` ile tek CPU komutunda komşuluk ayıklama; `ctz` ile boş bit atlama (**50–200 µs/chunk**). | Skaler 3D döngü ile 294K hücrelik tamponu doldurup 6×`Int32List(32768)` (~786 KB) maske üzerinden birleştirme yapar. | `_meshDirectSharpFaces` ([voxel_greedy_mesher.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/meshing/voxel_greedy_mesher.dart)) 32-bit bit-seviyesi mesher + 384-düzlem artımlı önbellek. |
| **`CaffeineMC/sodium` (Java / OpenGL)** | **RenderRegion** GPU bellek havuzu (bölge başına tek büyük buffer + sub-allocation); 16-byte altı paketli vertex; **Tommaso Checchi Cave Occlusion (`VisibilitySet`)**. | Her region değiştiğinde `createDeviceBuffer` ile yeni GPU buffer açar; 76 B/quad (köşe+index); mağara/terrain occlusion culling yok. | `QuarantinedBufferPool` ([voxel_gpu_buffers.dart](file:///Users/obenkucuk/dev/cube/lib/voxel/rendering/voxel_gpu_buffers.dart)) + **12 B/quad instanced** + 15-bit `VisibilitySet`. |
| **`PaperMC/Starlight` (Java)** | `16³` alt-chunk başına `Uniform(0/15)` / `NibbleArray(2048 B)` ışık haritası; sütun `heightmap`; sadece değişen sınır dalgasında (wavefront) iteratif BFS. | Her mesh işinde 9 chunk (`48×48×128 = 294.912` hücre) sıfırdan taranır; tek blok kırmada 9 chunk remesh = ~2.65M hücre işlemi. | Alt-chunk ışık hacmi + sütun heightmap önbelleği + yalnızca kirlenen alt-chunk ve sınır dalgası yayılımı. |
| **`veloren/veloren` (Rust)** | `BlockKind` (terrain) vs `SpriteKind` (dekoratör bitki/nesne) ayrımı; `Chonk` içinde kolon üstverisi (heightmap/biome) ve homojen alt-blok sıkıştırması. | Tüm bitkiler ve meşaleler aynı mesher döngüsünde ham float dizileri olarak örülür (`76 B/quad`). | Katı/sıvı küpler binary greedy mesher'dan; bitkiler/dekoratörler paylaşımlı çapraz-quad **12-byte instanced** kanaldan akar. |
| **`luanti-org/luanti` (C++)** | `MapBlock (16³)` + `param2` (8-bit sıvı/yön/renk durumu) + veri odaklı **`NodeBox`** tanımları. | 26 elemanlı sabit `enum BlockShape` ve mesher içinde yüzlerce satır prosedürel `if/else` merdiven/çit/ray kodu. | Veri odaklı `SubBox16` (`0..16` tam sayı alt-birim kutuları) — tek tanım hem mesher'ı hem `VoxelBody` fiziğini hem raycast'i besler. |
| **`PixelGuys/Cubyz` (Zig)** | `32³` bölge boyutu, `2^k` (`1, 2, 4, 8, 16, 32`) mesafe LOD kademeleri ve vertex-pulling / instanced quad sıkıştırma. | Tek LOD (`step=1`), 4 köşe + 6 index (`76–88 B/quad`). | `voxelRegionSize = 32`, `_supportedDetailSteps = [1, 2, 4, 8, 16, 32]` ve GPU instancing ile **12 B/quad** (6.3× daha az veri). |

### Kritik Darboğaz: `fluttely` ile Bizim Motorun Veri Yolu Farkı

```mermaid
flowchart LR
  subgraph Fluttely ["fluttely/voxel_game (Mevcut)"]
    F1["48x48x128 Tampon\n(294K hucre kopyala + BFS isik)"] --> F2["Skaler Mesher\n(216 B/quad Float32+Int32)"]
    F2 --> F3["22x TransferableTypedData\n(Isolate -> UI)"]
    F3 --> F4["UI Thread: PackedSurface.of\n+ PackedSurface.merge (Kopya)"]
    F4 --> F5["Yeni DeviceBuffer Tahsisi\n(76 B/quad GPU bellegi)"]
  end

  subgraph Ours ["Yeni Pure-Dart Motor + voxel_scene"]
    O1["16x16x16 Paletli Alt-Chunk\n(Uniform/Empty O(1) atlama)"] --> O2["32-bit Bitwise Greedy Mesher\n+ 384-Duzlem Artimli Onbellek"]
    O2 --> O3["Tek TransferableTypedData\n(Dogrudan 12 B/quad GPU Kaydi)"]
    O3 --> O4["UI Thread: Sifir Paketleme\nQuarantinedBufferPool'a Yaz"]
    O4 --> O5["Instanced Vertex Shader\n(12 B/quad = 6.3x kucuk)"]
  end
```

---

## 3. Su, Ağaçlar, Yapılar ve Alt-Bloklar: `fluttely` vs En İyi Pratikler

### 3.1 Su ve Sıvılar (`Water / Liquids`)

- **`fluttely/voxel_game` Nasıl Yapıyor?**
  - [liquid_flow.dart](https://github.com/fluttely/voxel_game/blob/main/packages/voxel_engine/lib/src/core/liquids/liquid_flow.dart) içinde iki ayrı blok ID'si (`water` kaynak ve `water_flow` akış) tutulur; yayılım mesafesi (`0..reach`) hücrenin içinde değil CPU'daki `Map<IVec3, int> _dist` sözlüğünde saklanır.
  - Mesher tüm sıvı bloklarının üst yüzeyini sabit `liquidTop = 0.875` yüksekliğinde çizer; akan su ile durgun göl arasında eğim (slope) yoktur.
  - Her akış adımı tekil `setBlock` çağırır; bu da `ChunkStreamer` içinde tüm `3×3` komşu kolonların remesh kuyruğuna girmesine yol açar.

- **En İyi Pratik (Best Practice):**
  1. **Hücre İçi Durum (`BlockState` / `param2`):** Her sıvı hücresinin üst bitlerinde 3-bit akış derinliği (`0 = kaynak/dolu`, `1..7 = azalan seviye`) ve 1-bit `falling` (şelale) bayrağı taşınır.
  2. **Pürüzsüz Yüzey Eğimi + Greedy Koruması:** Durgun deniz/göl yüzeylerinde tüm hücreler `level = 0` olduğu için **32-bit binary greedy mesher dev tek dikdörtgenler halinde birleştirmeye devam eder**. Yalnızca `level > 0` olan aktif akış kenarlarında `2×2` komşu ortalamasıyla eğimli köşe yüksekliği üretilir.
  3. **Toplu Tick & Alt-Chunk Sınırı:** Sıvı simülasyonu tick başına değişen hücreleri önce `16³` alt-chunk gruplarında toplar, ardından yalnızca gerçekten etkilenen alt-chunk'ları tek seferde kirletir (9 tam kolon remesh'i yerine yerel alt-chunk güncellemesi).

### 3.2 Ağaçlar, Bitkiler ve Yapılar (`Trees, Foliage & Structures`)

- **`fluttely/voxel_game` Nasıl Yapıyor?**
  - [trees.dart](https://github.com/fluttely/voxel_game/blob/main/packages/voxel_engine/lib/src/worldgen/features/trees.dart) ve [tree_canvas.dart](https://github.com/fluttely/voxel_game/blob/main/packages/voxel_engine/lib/src/worldgen/features/tree_canvas.dart) deterministik `ScatterGrid` üzerine kurulu olması bakımından paralel worker'lar için doğru bir fikirdir (her chunk komşu ağacın kendi içine düşen parçasını bağımsız üretir).
  - Ancak uygulama pahalıdır: Her ağaç için `17×40×17` boyutunda geçici bir `TreeCanvas` boyanır, ardından gömülü/uçan yaprakları ayıklamak için BFS flood-fill çalıştırılır ve bu esnada dokunulan her sütun için `groundAt` (6 oktav Simplex gürültüsü!) tekrar hesaplanır. Ayrıca chunk sınırına taşan bir ağaç, komşu 4 chunk tarafından **4 kez sıfırdan boyanıp flood-fill edilir**.
  - Çimen ve çiçekler (`cross`, `flower`) CPU'da bitki başına 8–20 köşeli ham `Float32List` dizileri üretir. Mağaralar (`CaveCarver`) 3D gürültüyü `16×128×16` hacmin her hücresinde (chunk başına 32.768 kez) hesaplar.

- **En İyi Pratik (Best Practice):**
  1. **2D Kolon Önbelleği (Heightmap + Biome Cache):** Chunk üretiminin başında `16×16` (+ marj) sütunlar için yükseklik, sıcaklık, nem ve nehir maskesi **tek geçişte** hesaplanıp düz `Int16List`/`Uint8List` tampona yazılır. Ağaçlar, yapılar ve yüzey katmanları gürültüyü bir daha çağırmaz.
  2. **3D Mağara Gürültüsünde `4×4×4` Trilinear Enterpolasyon (Minecraft / FastNoise2 standardı):** 3D gürültü yalnızca `5×33×5 = 825` köşe noktasında hesaplanır; ara hücreler 3 hızlı lineer enterpolasyonla doldurulur → **3D gürültü maliyetinde ~40× düşüş**.
  3. **`.vox` / `VoxelPrefab` Şablonları:** Ağaç varyantları ve yapılar offline veya motor başlangıcında bir kez doğrulanmış sıkışık `VoxelPrefab` (veya doğrudan `VoxReader` ile okunan `.vox` şemaları) olarak derlenir. Chunk üretirken flood-fill çalıştırılmaz; yalnızca prefab'ın mevcut chunk AABB'siyle kesişen dilimi doğrudan kopyalanır.
  4. **Instanced Cutout / Cross-Quad:** Bitkiler ve çiçekler için CPU'da 4 ayrı dikdörtgen vertex'i örmek yerine paylaşımlı bir çapraz-quad şablonu ve bitki başına tek **12-byte instance kaydı** gönderilir.

### 3.3 Alt-Blok Şekilleri (`VoxelShape` / `NodeBox`)

- **`fluttely/voxel_game` Nasıl Yapıyor?**
  - 26 elemanlı sabit `enum BlockShape` ([block_shape.dart](https://github.com/fluttely/voxel_game/blob/main/packages/voxel_engine/lib/src/core/grid/block_shape.dart)) ve `ChunkMesher` içinde yüzlerce satırlık özel `_ladder`, `_rail`, `_fence` metotları vardır; çarpışma kutuları ise `block_collision.dart` içinde ayrı bir `switch` tablosunda tekrarlanır.

- **En İyi Pratik (Best Practice — Luanti `NodeBox` + `cube` `VoxelBlockShape` Birleşimi):**
  - Blok geometrisini **iki katmanlı** tanımlamak:
    1. **Kaba Yüzey Sınıfı:** `fullCube`, `roundedCube` (`cube` pahlı küpleri), `liquid`, `cross`, `subBoxes`.
    2. **Veri Odaklı `SubBox16` Tanımı (`0..16` tam sayı alt-birim koordinatları):** Basamak, merdiven, çit kolları, ray ve kapı panelleri sabit kodlu dallar yerine bir `List<SubBox16>` verisiyle ifade edilir.
  - **Tek Doğruluk Kaynağı (Single Source of Truth):** Mesher sınır kutularını çizmek için, `VoxelBody` AABB süpürme fiziği için ve `raycast` seçim kutusu için **aynı `SubBox16` listesini** okur.
