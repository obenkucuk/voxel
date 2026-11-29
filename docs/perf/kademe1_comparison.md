# Faz 4 — Kademe-1 A/B Benchmark Raporu (Stok `fluttely` vs `voxel_engine` + `voxel_scene`)

- **Donanım / Ortam:** Apple M3 Pro · macOS · `1600×900 @2.0x` · `120.0 Hz` (`screenLocked: false`)
- **Araç Zinciri:** FVM Flutter `3.50.0` (Dart `3.14.0`), `flutter_scene: 0.24.6` (Release build)
- **Kapsam:** `fluttely/voxel_game` oyun kodunda **0 satır Dart motor/render dönüşümü** (`pubspec.yaml` üzerinden yalnızca `dependency_overrides` ile `voxel_engine` ve `voxel_scene` bağlandı; `voxel_game` test paketinde **477 / 477 test** geçti). Her iki tarafta da aynı `Seed 2024`, aynı `WorldGenSpec`, aynı moblar ve aynı `example/lib/benchmark.dart` (`PlayerSpec.xp` upstream hatası `copyWith` ile düzeltilmiş olarak) koşulmuştur.
- **Ham Veriler:**
  - Stok baseline: [baseline_fluttely.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/baseline_fluttely.jsonl) (18 çalıştırma)
  - Kademe-1 aday: [candidate_kademe1.jsonl](file:///Users/obenkucuk/dev/voxel/docs/perf/candidate_kademe1.jsonl) (18 çalıştırma)

---

## 1. A/B Karşılaştırma Özeti (`run_benchmark.dart --compare`)

| run | metric | before | after | change |
|:--|:--|--:|--:|--:|
| orbit:6 | fps | 120.8 | 121 | +0% |
| orbit:6 | hitches | 0 | 0 | |
| orbit:6 | frame p99 ms | 8.34 | 8.34 | +0% |
| orbit:6 | view judder | 0.01 | 0.00 | -100% |
| orbit:6 | still frames | 0 | 0 | |
| orbit:6 | GPU latency p50 ms | 4.93 | 5.07 | +3% |
| orbit:6 | GPU latency p99 ms | 5.95 | 6.14 | +3% |
| orbit:6 | UI p50 ms | 0.90 | 0.89 | -1% |
| orbit:6 | UI p99 ms | 1.28 | 1.20 | -6% |
| orbit:6 | encode p50 ms | 0.75 | 0.74 | -1% |
| orbit:6 | sim p99 ms | 0.07 | 0.07 | +0% |
| orbit:6 | step p50 ms | 0.05 | 0.05 | +0% |
| orbit:6 | step p99 ms | 0.08 | 0.07 | -12% |
| orbit:6 | raster p99 ms | 1.95 | 1.95 | +0% |
| orbit:6 | fill ms | 305 | 291 | -5% |
| orbit:6 | faces | 192548 | 193775 | +1% |
| orbit:6 | RSS MB | 284 | 281 | -1% |
| orbit:12 | fps | 108.5 | 121 | +12% |
| orbit:12 | hitches | 0 | 0 | |
| orbit:12 | frame p99 ms | 8.34 | 8.34 | +0% |
| orbit:12 | view judder | 0.02 | 0.01 | -50% |
| orbit:12 | still frames | 0 | 0 | |
| orbit:12 | GPU latency p50 ms | 5.42 | 6.11 | +13% |
| orbit:12 | GPU latency p99 ms | 6.78 | 8.91 | +31% |
| orbit:12 | UI p50 ms | 1.39 | 1.48 | +6% |
| orbit:12 | UI p99 ms | 1.86 | 2.04 | +10% |
| orbit:12 | encode p50 ms | 1.29 | 1.38 | +7% |
| orbit:12 | sim p99 ms | 0.11 | 0.12 | +9% |
| orbit:12 | step p50 ms | 0.05 | 0.05 | +0% |
| orbit:12 | step p99 ms | 0.12 | 0.13 | +8% |
| orbit:12 | raster p99 ms | 1.75 | 1.55 | -11% |
| orbit:12 | fill ms | 873 | 798 | -9% |
| orbit:12 | faces | 703592 | 707837 | +1% |
| orbit:12 | RSS MB | 428 | 373 | -13% |
| fly:6 | fps | 121 | 121 | +0% |
| fly:6 | hitches | 0 | 0 | |
| fly:6 | frame p99 ms | 8.34 | 8.34 | +0% |
| fly:6 | view judder | 0.07 | 0.06 | -14% |
| fly:6 | still frames | 3 | 3 | +0% |
| fly:6 | GPU latency p50 ms | 5.14 | 5.01 | -3% |
| fly:6 | GPU latency p99 ms | 6.45 | 6.30 | -2% |
| fly:6 | UI p50 ms | 0.78 | 0.88 | +13% |
| fly:6 | UI p99 ms | 2.57 | 1.44 | -44% |
| fly:6 | encode p50 ms | 0.64 | 0.73 | +14% |
| fly:6 | sim p99 ms | 1.74 | 0.23 | -87% |
| fly:6 | step p50 ms | 0.05 | 0.05 | +0% |
| fly:6 | step p99 ms | 1.89 | 0.31 | -84% |
| fly:6 | raster p99 ms | 2.31 | 1.92 | -17% |
| fly:6 | fill ms | 273 | 274 | +0% |
| fly:6 | faces | 192548 | 193775 | +1% |
| fly:6 | RSS MB | 312 | 309 | -1% |
| fly:12 | fps | 119.9 | 120.8 | +1% |
| fly:12 | hitches | 5 | 2 | -60% |
| fly:12 | frame p99 ms | 8.34 | 8.34 | +0% |
| fly:12 | view judder | 0.20 | 0.20 | +0% |
| fly:12 | still frames | 6 | 7 | +17% |
| fly:12 | GPU latency p50 ms | 4.97 | 5.11 | +3% |
| fly:12 | GPU latency p99 ms | 8.68 | 8.43 | -3% |
| fly:12 | UI p50 ms | 1.30 | 1.34 | +3% |
| fly:12 | UI p99 ms | 3.35 | 2.04 | -39% |
| fly:12 | encode p50 ms | 1.19 | 1.21 | +2% |
| fly:12 | sim p99 ms | 1.92 | 0.34 | -82% |
| fly:12 | step p50 ms | 0.05 | 0.05 | +0% |
| fly:12 | step p99 ms | 1.90 | 0.38 | -80% |
| fly:12 | raster p99 ms | 1.68 | 1.54 | -8% |
| fly:12 | fill ms | 829 | 762 | -8% |
| fly:12 | faces | 703592 | 707837 | +1% |
| fly:12 | RSS MB | 472 | 388 | -18% |
| mobs:6 | fps | 121 | 120.8 | -0% |
| mobs:6 | hitches | 0 | 0 | |
| mobs:6 | frame p99 ms | 8.34 | 8.34 | +0% |
| mobs:6 | view judder | 0.02 | 0.01 | -50% |
| mobs:6 | still frames | 0 | 0 | |
| mobs:6 | GPU latency p50 ms | 4.97 | 5.03 | +1% |
| mobs:6 | GPU latency p99 ms | 6.06 | 6.17 | +2% |
| mobs:6 | UI p50 ms | 1.77 | 1.76 | -1% |
| mobs:6 | UI p99 ms | 2.85 | 2.82 | -1% |
| mobs:6 | encode p50 ms | 1.24 | 1.24 | +0% |
| mobs:6 | sim p99 ms | 1.02 | 0.97 | -5% |
| mobs:6 | step p50 ms | 0.26 | 0.25 | -4% |
| mobs:6 | step p99 ms | 1.08 | 1.02 | -6% |
| mobs:6 | raster p99 ms | 2.28 | 2.32 | +2% |
| mobs:6 | fill ms | 291 | 273 | -6% |
| mobs:6 | faces | 192548 | 193775 | +1% |
| mobs:6 | RSS MB | 365 | 359 | -2% |
| orbit:6 --edits=64 | fps | 121 | 121 | +0% |
| orbit:6 --edits=64 | hitches | 0 | 0 | |
| orbit:6 --edits=64 | frame p99 ms | 8.34 | 8.34 | +0% |
| orbit:6 --edits=64 | view judder | 0.02 | 0.01 | -50% |
| orbit:6 --edits=64 | still frames | 0 | 0 | |
| orbit:6 --edits=64 | GPU latency p50 ms | 5.18 | 5.03 | -3% |
| orbit:6 --edits=64 | GPU latency p99 ms | 6.10 | 6.09 | -0% |
| orbit:6 --edits=64 | UI p50 ms | 0.90 | 0.89 | -1% |
| orbit:6 --edits=64 | UI p99 ms | 1.41 | 1.25 | -11% |
| orbit:6 --edits=64 | encode p50 ms | 0.73 | 0.76 | +4% |
| orbit:6 --edits=64 | sim p99 ms | 0.17 | 0.12 | -29% |
| orbit:6 --edits=64 | step p50 ms | 0.05 | 0.05 | +0% |
| orbit:6 --edits=64 | step p99 ms | 0.16 | 0.15 | -6% |
| orbit:6 --edits=64 | raster p99 ms | 1.96 | 1.93 | -2% |
| orbit:6 --edits=64 | fill ms | 290 | 279 | -4% |
| orbit:6 --edits=64 | faces | 192548 | 193775 | +1% |
| orbit:6 --edits=64 | RSS MB | 287 | 282 | -2% |

---

## 2. Öne Çıkan Bulgular

1. **Streaming & UI Thread Takılmalarında Büyük Düşüş (`fly:6`, `fly:12`):**
   - `fly:6` **sim p99:** `1.74 ms → 0.23 ms` (**-87%**), **UI p99:** `2.57 ms → 1.44 ms` (**-44%**), **step p99:** `1.89 ms → 0.31 ms` (**-84%**).
   - `fly:12` **sim p99:** `1.92 ms → 0.34 ms` (**-82%**), **UI p99:** `3.35 ms → 2.04 ms` (**-39%**), **hitches:** `5 → 2` (**-60%**).
   - Neden: `ChunkWorkerPool` içindeki kesin uzaysal shard sabitlemesi + işçi başına 256 sütunluk LRU revizyon önbelleği sayesinde UI thread'in her mesh işinde `288 KB` komşu hacmi kopyalaması ortadan kalktı.
2. **Geniş Görüş Mesafesinde (`orbit:12`) Sabit `120 Hz` Kilit ve Düşük Bellek:**
   - Stok `orbit:12` `108.5 ±10.1 fps` ile kare düşürürken Kademe-1 **`121.0 ±0.00 fps`** ile tam `120 Hz` kilitli kaldı (**+12% FPS**).
   - **RSS bellek kullanımı:** `orbit:12`'de `428 MB → 373 MB` (**-13%**), `fly:12`'de `472 MB → 388 MB` (**-18%**). (Quad başına `12 byte` `uvec3` instance kaydı + `QuarantinedBufferPool`).
3. **Dünya Üretimi Aynıyken Bile Daha Hızlı Dolum (`fill ms`):**
   - Kademe-1'de `worldgen` algoritması stok ile birebir aynı tutulmasına rağmen `orbit:12` `fill ms` `873 ms → 798 ms` (**-9%**), `fly:12` `829 ms → 762 ms` (**-8%**) düştü (mesher + ışık BFS + 12B paketleme hızı).
4. **Blok Düzenleme Patlaması (`orbit:6 --edits=64`):**
   - **sim p99:** `0.17 ms → 0.12 ms` (**-29%**), **UI p99:** `1.41 ms → 1.25 ms` (**-11%**).
5. **Faz 5 İçin Gelişim Alanı:**
   - `orbit:12`'de `GPU latency p50/p99` (`5.42 → 6.11 ms`, `6.78 → 8.91 ms`) için `InstancedTerrainGeometry` gölge/derinlik geçişlerinde hafif bir `TerrainDepthVertex` (yalnızca `w0`+`w1` konum çözen sade derinlik vertex shader'ı, renk/ışık/AO hesaplamadan) ve Faz 5'te yeni nesil `worldgen` (2D kolon önbelleği, `4×4×4` trilinear mağara gürültüsü, `VoxelPrefab` yapılar) hedeflenebilir.
