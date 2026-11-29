# Faz 5 — Kademe-2 A/B Benchmark Raporu (Yeni Nesil `worldgen` + `VoxelPrefab` + `4×4` Bölge + Shader LUT)

- **Donanım / Ortam:** Apple M3 Pro · macOS · `1600×900 @2.0x` · `120.0 Hz` (`screenLocked: false`)
- **Araç Zinciri:** FVM Flutter `3.50.0` (Dart `3.14.0`), `flutter_scene: 0.24.6` (Release build)
- **Eklenen Optimizasyonlar (Kademe-2):**
  1. `4 × 4 × 4` trilinear mağara gürültüsü (`CaveCarver` + sıfır-ayırmalı `CaveChunkGrid`).
  2. Kalıcı `4096` girişli 2D kolon önbelleği ve tek geçişli iklim hesaplaması (`SpecGenerator` + `28×28` yeniden kullanılan `_Columns`).
  3. Flood-fill'siz `VoxelPrefab` ağaç arşetip önbelleği (`TreePrefabCache`) + `PrefabStructure` / `ChunkWriter.placePrefab`.
  4. Paket 50-bit tamsayı anahtarlı, çift tamponlu (sıfır-ayırmalı) `LiquidFlow`.
  5. `VoxelChunkView` varsayılan `regionChunks = 4` (`64×64 m` bölgeler → Metal draw call sayısı ~3.4× azaldı) + `terrain_instanced.vert` sabit LUT dizileri.
- **Ham Veriler:**
  - Stok baseline: [baseline_fluttely.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/baseline_fluttely.jsonl) (18 çalıştırma)
  - Kademe-1 aday: [candidate_kademe1.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/candidate_kademe1.jsonl) (18 çalıştırma)
  - Kademe-2 aday: [candidate_kademe2.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/candidate_kademe2.jsonl) (18 çalıştırma)

---

## 1. Kademe-2 Medyan Özeti

| run | n | fps | hitches | frame p99 ms | view judder | still frames | GPU latency p50 ms | GPU latency p99 ms | UI p50 ms | UI p99 ms | encode p50 ms | sim p99 ms | step p50 ms | step p99 ms | raster p99 ms | fill ms | faces | RSS MB |
|:--|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| orbit:6 | 3 | 121 ±0.13 | 0 | 8.34 | 0.01 | 0 | 5.05 ±0.10 | 6.06 | 0.71 | 0.99 | 0.57 | 0.07 | 0.05 | 0.09 | 2.25 | 220 | 137433 | 282 |
| orbit:12 | 3 | 121 ±0.13 | 0 | 8.34 | 0.01 | 0 | 5.37 ±0.12 | 8.21 | 0.95 | 1.32 | 0.83 | 0.11 | 0.05 | 0.12 | 2.10 | 660 | 495228 | 376 |
| fly:6 | 3 | 120.8 ±0.00 | 0 | 8.34 | 0.06 | 3 | 4.95 ±0.06 | 6.35 | 0.70 | 1.24 | 0.57 | 0.34 | 0.05 | 0.45 | 2.37 | 220 | 137433 | 309 |
| fly:12 | 3 | 120.8 ±0.13 | 0 | 8.34 | 0.17 | 7 | 4.79 ±0.08 | 7.43 | 0.96 | 1.74 | 0.84 | 0.58 | 0.05 | 0.67 | 1.99 | 645 | 495228 | 389 |
| mobs:6 | 3 | 121 ±0.13 | 0 | 8.34 | 0.01 | 0 | 4.87 ±0.04 | 5.95 | 1.63 | 2.68 | 1.10 | 0.99 | 0.25 | 1.04 | 2.16 | 233 | 137433 | 361 |
| orbit:6 --edits=64 | 3 | 121 ±0.13 | 0 | 8.34 | 0.01 | 0 | 5.07 ±0.09 | 6.20 | 0.71 | 1.07 | 0.58 | 0.17 | 0.05 | 0.16 | 2.34 | 232 | 137433 | 282 |

---

## 2. Öne Çıkan Karşılaştırmalar (Stok `fluttely` → Kademe-2)

| Senaryo | Metrik | Stok `fluttely` | Kademe-1 | Kademe-2 | Stok → Kademe-2 Değişim |
|:--|:--|--:|--:|--:|--:|
| **`orbit:12`** | FPS | `108.5 ±10.1` | `121.0 ±0.00` | **`121.0 ±0.13`** | **+12% (120 Hz kilit)** |
| | Dünya dolum (`fill ms`) | `873 ms` | `798 ms` | **`660 ms`** | **-24%** |
| | `UI p50 / p99` | `1.39 / 1.86 ms` | `1.48 / 2.04 ms` | **`0.95 / 1.32 ms`** | **-32% / -29%** |
| | `encode p50` | `1.29 ms` | `1.38 ms` | **`0.83 ms`** | **-36%** |
| | `GPU latency p50` | `5.42 ms` | `6.11 ms` | **`5.37 ms`** | **-1%** |
| | `RSS MB` | `428 MB` | `373 MB` | **`376 MB`** | **-12%** |
| **`fly:12`** | Hitch sayısı (`hitches`) | `5` | `2` | **`0`** | **-100% (sıfır takılma)** |
| | Dünya dolum (`fill ms`) | `829 ms` | `762 ms` | **`645 ms`** | **-22%** |
| | `UI p50 / p99` | `1.30 / 3.35 ms` | `1.34 / 2.04 ms` | **`0.96 / 1.74 ms`** | **-26% / -48%** |
| | `sim p99` | `1.92 ms` | `0.34 ms` | **`0.58 ms`** | **-70%** |
| | `encode p50` | `1.19 ms` | `1.21 ms` | **`0.84 ms`** | **-29%** |
| | `GPU latency p50 / p99` | `4.97 / 8.68 ms` | `5.11 / 8.43 ms` | **`4.79 / 7.43 ms`** | **-4% / -14%** |
| | `RSS MB` | `472 MB` | `388 MB` | **`389 MB`** | **-18%** |
| **`fly:6`** | Dünya dolum (`fill ms`) | `273 ms` | `274 ms` | **`220 ms`** | **-19%** |
| | `UI p99` | `2.57 ms` | `1.44 ms` | **`1.24 ms`** | **-52%** |
| | `sim p99` | `1.74 ms` | `0.23 ms` | **`0.34 ms`** | **-80%** |
| **`orbit:6`** | Dünya dolum (`fill ms`) | `305 ms` | `291 ms` | **`220 ms`** | **-28%** |
| | `UI p50 / p99` | `0.90 / 1.28 ms` | `0.89 / 1.20 ms` | **`0.71 / 0.99 ms`** | **-21% / -23%** |
| | `encode p50` | `0.75 ms` | `0.74 ms` | **`0.57 ms`** | **-24%** |
| **`mobs:6`** | Dünya dolum (`fill ms`) | `291 ms` | `273 ms` | **`233 ms`** | **-20%** |
| | `encode p50` | `1.24 ms` | `1.24 ms` | **`1.10 ms`** | **-11%** |
| **`orbit:6 --edits=64`** | Dünya dolum (`fill ms`) | `290 ms` | `279 ms` | **`232 ms`** | **-20%** |
| | `UI p50 / p99` | `0.90 / 1.41 ms` | `0.89 / 1.25 ms` | **`0.71 / 1.07 ms`** | **-21% / -24%** |
| | `encode p50` | `0.73 ms` | `0.76 ms` | **`0.58 ms`** | **-21%** |

*(İlk soğuk açılış smoke çalıştırması `fillMs`: Stok `1611 ms` → Kademe-1 `952 ms` → Kademe-2 **`367 ms`**, **4.39× daha hızlı**.)*

---

## 3. Tam A/B Çıktıları (`run_benchmark.dart --compare`)

### Stok Baseline vs Kademe-2

| run | metric | before | after | change |
|:--|:--|--:|--:|--:|
| orbit:6 | fps | 120.8 | 121 | +0% |
| orbit:6 | GPU latency p50 ms | 4.93 | 5.05 | +2% |
| orbit:6 | UI p50 ms | 0.90 | 0.71 | -21% |
| orbit:6 | UI p99 ms | 1.28 | 0.99 | -23% |
| orbit:6 | encode p50 ms | 0.75 | 0.57 | -24% |
| orbit:6 | fill ms | 305 | 220 | -28% |
| orbit:6 | faces | 192548 | 137433 | -29% |
| orbit:12 | fps | 108.5 | 121 | +12% |
| orbit:12 | GPU latency p50 ms | 5.42 | 5.37 | -1% |
| orbit:12 | UI p50 ms | 1.39 | 0.95 | -32% |
| orbit:12 | UI p99 ms | 1.86 | 1.32 | -29% |
| orbit:12 | encode p50 ms | 1.29 | 0.83 | -36% |
| orbit:12 | fill ms | 873 | 660 | -24% |
| orbit:12 | faces | 703592 | 495228 | -30% |
| orbit:12 | RSS MB | 428 | 376 | -12% |
| fly:6 | UI p50 ms | 0.78 | 0.70 | -10% |
| fly:6 | UI p99 ms | 2.57 | 1.24 | -52% |
| fly:6 | sim p99 ms | 1.74 | 0.34 | -80% |
| fly:6 | step p99 ms | 1.89 | 0.45 | -76% |
| fly:6 | fill ms | 273 | 220 | -19% |
| fly:12 | fps | 119.9 | 120.8 | +1% |
| fly:12 | hitches | 5 | 0 | -100% |
| fly:12 | GPU latency p50 ms | 4.97 | 4.79 | -4% |
| fly:12 | GPU latency p99 ms | 8.68 | 7.43 | -14% |
| fly:12 | UI p50 ms | 1.30 | 0.96 | -26% |
| fly:12 | UI p99 ms | 3.35 | 1.74 | -48% |
| fly:12 | encode p50 ms | 1.19 | 0.84 | -29% |
| fly:12 | sim p99 ms | 1.92 | 0.58 | -70% |
| fly:12 | fill ms | 829 | 645 | -22% |
| fly:12 | faces | 703592 | 495228 | -30% |
| fly:12 | RSS MB | 472 | 389 | -18% |
| mobs:6 | GPU latency p50 ms | 4.97 | 4.87 | -2% |
| mobs:6 | UI p50 ms | 1.77 | 1.63 | -8% |
| mobs:6 | encode p50 ms | 1.24 | 1.10 | -11% |
| mobs:6 | fill ms | 291 | 233 | -20% |
| orbit:6 --edits=64 | UI p50 ms | 0.90 | 0.71 | -21% |
| orbit:6 --edits=64 | UI p99 ms | 1.41 | 1.07 | -24% |
| orbit:6 --edits=64 | encode p50 ms | 0.73 | 0.58 | -21% |
| orbit:6 --edits=64 | fill ms | 290 | 232 | -20% |
