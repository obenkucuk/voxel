import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/voxel_engine.dart';

void main() {
  test('CaveCarver CaveChunkGrid matches CaveCarver.carved bit-for-bit across boundaries', () {
    final carver = CaveCarver(
      cave: simplexNoise(2024 ^ 0x6789ABC, 0.050, 2),
      cavern: simplexNoise(2024 ^ 0x789ABCD, 0.020, 2),
      seaLevel: 20,
    );
    final grid = carver.createChunkGrid();

    for (final (cx, cz) in const [(-3, -2), (-1, 0), (0, 0), (2, -1)]) {
      final ox = cx * ChunkSize.sizeX;
      final oz = cz * ChunkSize.sizeZ;
      const surface = 72;
      grid.fillChunk(ox, oz, surface);
      for (var z = 0; z < ChunkSize.sizeZ; z++) {
        for (var x = 0; x < ChunkSize.sizeX; x++) {
          for (var y = 2; y < surface; y++) {
            expect(
              grid.carvedLocal(x, y, z, surface),
              carver.carved(ox + x, y, oz + z, surface),
              reason: 'mismatch at ($cx,$cz) local ($x,$y,$z)',
            );
          }
        }
      }
    }
  });

  test('CaveCarver CaveChunkGrid handles negative cavernBelowY and low maxSurfaceY < 3 without stale data', () {
    final carver = CaveCarver(
      cave: simplexNoise(2024 ^ 0x6789ABC, 0.050, 2),
      cavern: simplexNoise(2024 ^ 0x789ABCD, 0.020, 2),
      seaLevel: -10,
      minDepth: 0,
      cavernBelowY: -10,
    );
    final grid = carver.createChunkGrid();
    grid.fillChunk(0, 0, 60);
    grid.fillChunk(16, 0, 2);

    for (var lz = 0; lz < ChunkSize.sizeZ; lz++) {
      for (var lx = 0; lx < ChunkSize.sizeX; lx++) {
        expect(
          grid.carvedLocal(lx, 1, lz, 2),
          carver.carved(16 + lx, 1, lz, 2),
          reason: 'mismatch at local ($lx, 1, $lz)',
        );
      }
    }
  });

  test('SpecGenerator 2D column cache, TreePrefabCache, and PrefabStructure generate deterministically without border seams', () {
    final ids = <String, int>{
      'air': 0,
      'bedrock': 1,
      'stone': 2,
      'dirt': 3,
      'grass': 4,
      'water': 5,
      'log': 6,
      'leaves': 7,
      'vine': 8,
    };
    final hut = VoxelPrefab.fromCells(
      width: 3,
      height: 2,
      depth: 3,
      anchorX: 1,
      anchorY: 0,
      anchorZ: 1,
      cells: const [(x: 0, y: 0, z: 0, value: 1), (x: 2, y: 0, z: 2, value: 1), (x: 1, y: 1, z: 1, value: 2)],
    );
    final spec = WorldGenSpec(
      biomes: const [
        Biome(
          'forest',
          top: 'grass',
          under: 'dirt',
          trees: [
            TreeSpec.oak(log: 'log', leaves: 'leaves', minHeight: 5, maxHeight: 7),
            TreeSpec(TreeShape.jungle, log: 'log', leaves: 'leaves', vines: 'vine', minHeight: 9, maxHeight: 11),
          ],
          treeChance: 18,
        ),
      ],
      structures: [
        StructureSpec(
          'hut',
          PrefabStructure(prefab: hut, paletteByName: const {1: 'stone', 2: 'leaves'}),
          chance: 1.0,
          regionChunks: 2,
        ),
      ],
    );

    final genA = spec.compile(ids, 2024);
    final genB = spec.compile(ids, 2024);

    // Column heights & biomes stay identical whether queried before or after chunk generation.
    final preHeights = [
      for (var z = -16; z < 16; z += 3)
        for (var x = -16; x < 16; x += 3) (x, z, genA.surfaceHeight(x, z), genA.biomeAt(x, z).name),
    ];

    final chunksA = <ChunkPos, Uint8List>{};
    for (var cz = -2; cz <= 1; cz++) {
      for (var cx = -2; cx <= 1; cx++) {
        chunksA[(x: cx, z: cz)] = genA.generateIn(cx, cz, 0);
      }
    }
    // Reverse generation order on genB must produce byte-identical chunks despite caches.
    for (var cz = 1; cz >= -2; cz--) {
      for (var cx = 1; cx >= -2; cx--) {
        final b = genB.generateIn(cx, cz, 0);
        expect(b, equals(chunksA[(x: cx, z: cz)]), reason: 'chunk ($cx,$cz) order-independent determinism');
      }
    }

    for (final (x, z, h, biome) in preHeights) {
      expect(genA.surfaceHeight(x, z), h);
      expect(genA.biomeAt(x, z).name, biome);
    }

    // Verify PrefabStructure stamped blocks cleanly via ChunkWriter.placePrefab.
    final buf = Uint8List(ChunkSize.volume);
    final writer = ChunkWriter(buf, 0, 0);
    writer.placePrefab(hut, 15, 20, 15, palette: [0, 2, 7]);
    expect(buf[ChunkSize.index(14, 20, 14)], 2);
    // (16, 20, 16) lies cleanly clipped in chunk (1, 0) / (1, 1) without throwing.
  });

  test('imul32/umul32, worldHash, terrainVoxelTint, and FastNoiseLite match BigInt 32-bit wraparound parity', () {
    BigInt u32(BigInt v) => v & BigInt.from(0xFFFFFFFF);
    int i32Big(BigInt v) => u32(v).toSigned(32).toInt();

    int bigWorldHash(int seed, int x, int y, int z) {
      final bx = BigInt.from(x);
      final by = BigInt.from(y);
      final bz = BigInt.from(z);
      final bs = u32(BigInt.from(seed));
      var h =
          u32(bx * BigInt.from(73856093)) ^
          u32(by * BigInt.from(19349663)) ^
          u32(bz * BigInt.from(83492791)) ^
          u32(bs * BigInt.from(2654435761));
      h ^= h >> 13;
      h = u32(h * BigInt.from(0x5bd1e995));
      h ^= h >> 15;
      return h.toInt();
    }

    double bigVoxelTint(int x, int y, int z) {
      var h =
          u32(BigInt.from(x) * BigInt.from(73856093)) ^
          u32(BigInt.from(y) * BigInt.from(19349663)) ^
          u32(BigInt.from(z) * BigInt.from(83492791));
      h ^= h >> 13;
      h = u32(h * BigInt.from(0x5bd1e995));
      h ^= h >> 15;
      return 0.93 + (h.toInt() % 1000) / 1000.0 * 0.14;
    }

    int bigNoiseHash2(int seed, int x, int y) {
      final s = i32Big(BigInt.from(seed));
      final xp = i32Big(BigInt.from(x) * BigInt.from(501125321));
      final yp = i32Big(BigInt.from(y) * BigInt.from(1136930381));
      final h = i32Big(BigInt.from(s ^ xp ^ yp));
      return i32Big(BigInt.from(h) * BigInt.from(0x27d4eb2d));
    }

    int bigNoiseHash3(int seed, int x, int y, int z) {
      final s = i32Big(BigInt.from(seed));
      final xp = i32Big(BigInt.from(x) * BigInt.from(501125321));
      final yp = i32Big(BigInt.from(y) * BigInt.from(1136930381));
      final zp = i32Big(BigInt.from(z) * BigInt.from(1720413743));
      final h = i32Big(BigInt.from(s ^ xp ^ yp ^ zp));
      return i32Big(BigInt.from(h) * BigInt.from(0x27d4eb2d));
    }

    const intSamples = <int>[0, 1, -1, 1337, -987654321, 123456789, 0x7FFFFFFF, -0x80000000, 0xDEADBEEF, -0x12345678];
    for (final a in intSamples) {
      for (final b in intSamples) {
        expect(imul32(a, b), i32Big(BigInt.from(a) * BigInt.from(b)), reason: 'imul32($a, $b)');
        expect(umul32(a, b), u32(BigInt.from(a) * BigInt.from(b)).toInt(), reason: 'umul32($a, $b)');
      }
    }

    const coords = <(int, int, int, int)>[
      (0, 0, 0, 0),
      (2024, 17, 64, -31),
      (0x7FFFFFFF, 100000000, -200000000, 300000000),
      (-1234567890, -0x40000000, 0x3FFFFFFF, -987654321),
      (0xDEADBEEF, 0x7FFFFFFF, -0x80000000, 0x12345678),
    ];
    for (final (seed, x, y, z) in coords) {
      expect(worldHash(seed, x, y, z), bigWorldHash(seed, x, y, z), reason: 'worldHash($seed,$x,$y,$z)');
      expect(ChunkMesher.voxelTint(x, y, z), bigVoxelTint(x, y, z), reason: 'voxelTint($x,$y,$z)');
      expect(noiseHash2(seed, x, z), bigNoiseHash2(seed, x, z), reason: 'noiseHash2($seed,$x,$z)');
      expect(noiseHash3(seed, x, y, z), bigNoiseHash3(seed, x, y, z), reason: 'noiseHash3($seed,$x,$y,$z)');
    }

    // Verify all FastNoiseLite noise types in 2D/3D with large/negative coordinates & large seeds.
    const testSeeds = <int>[1337, -1234567890, 0x7FFFFFFF];
    const testPos = <double>[0.25, -100000.75, 500000000.5, -500000000.5];
    for (final type in NoiseType.values) {
      for (final seed in testSeeds) {
        final noise = FastNoiseLite(seed: seed)
          ..noiseType = type
          ..frequency = 1.0;
        for (final p in testPos) {
          final v2 = noise.getNoise2(p, -p * 0.5 + 3.125);
          final v3 = noise.getNoise3(p, -p * 0.25 + 1.5, p * 0.125 - 7.75);
          expect(v2.isFinite, isTrue, reason: '$type 2D finite at seed=$seed p=$p');
          expect(v3.isFinite, isTrue, reason: '$type 3D finite at seed=$seed p=$p');
        }
      }
    }

    // Pin exact 64-bit VM values across all 5 noise types at large/negative coords and large seed.
    double evalNoise(NoiseType type, {required bool is3d}) {
      final n = FastNoiseLite(seed: 0x7FFFFFFF)
        ..noiseType = type
        ..frequency = 1.0;
      return is3d ? n.getNoise3(500000000.375, -123456789.25, 98765432.625) : n.getNoise2(500000000.375, -123456789.25);
    }

    expect(evalNoise(NoiseType.openSimplex2, is3d: false), closeTo(0.09069560299325621, 1e-12));
    expect(evalNoise(NoiseType.openSimplex2, is3d: true), closeTo(-0.5385509205208394, 1e-12));
    expect(evalNoise(NoiseType.openSimplex2S, is3d: false), closeTo(0.0873146242885148, 1e-12));
    expect(evalNoise(NoiseType.openSimplex2S, is3d: true), closeTo(0.22093858294812246, 1e-12));
    expect(evalNoise(NoiseType.perlin, is3d: false), closeTo(0.09696555439695224, 1e-12));
    expect(evalNoise(NoiseType.perlin, is3d: true), closeTo(-0.06092373030612571, 1e-12));
    expect(evalNoise(NoiseType.value, is3d: false), closeTo(0.3228814911470863, 1e-12));
    expect(evalNoise(NoiseType.value, is3d: true), closeTo(-0.3276954374162626, 1e-12));
    expect(evalNoise(NoiseType.cellular, is3d: false), closeTo(-0.44254508301488293, 1e-12));
    expect(evalNoise(NoiseType.cellular, is3d: true), closeTo(-0.7228164178140246, 1e-12));
  });
}
