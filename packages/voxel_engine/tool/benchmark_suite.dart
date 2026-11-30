// Self-contained pure-Dart benchmark suite for voxel_engine hotspots.
// Run: fvm dart run tool/benchmark_suite.dart [--json]
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/codec.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/spatial.dart';

double _median(List<double> values) {
  final copy = List<double>.from(values)..sort();
  final mid = copy.length ~/ 2;
  return copy.length.isOdd ? copy[mid] : (copy[mid - 1] + copy[mid]) * 0.5;
}

double _p95(List<double> values) {
  final copy = List<double>.from(values)..sort();
  final idx = ((copy.length - 1) * 0.95).round().clamp(0, copy.length - 1);
  return copy[idx];
}

final double _ticksToMicros = 1000000.0 / Stopwatch().frequency;

Map<String, Object> _measure(String name, int Function() body, {int warmup = 2, int samples = 9, String unit = 'us'}) {
  var sink = 0;
  for (var i = 0; i < warmup; i++) {
    sink ^= body();
  }
  final watch = Stopwatch();
  final timings = <double>[];
  for (var i = 0; i < samples; i++) {
    watch
      ..reset()
      ..start();
    sink ^= body();
    watch.stop();
    timings.add(watch.elapsedTicks * _ticksToMicros);
  }
  return {
    'name': name,
    'medianUs': double.parse(_median(timings).toStringAsFixed(2)),
    'p95Us': double.parse(_p95(timings).toStringAsFixed(2)),
    'samples': samples,
    'unit': unit,
    'checksum': sink,
  };
}

/// Deterministic multi-chunk carved solid (`48 × 48 × 48`, ~65k occupied cells)
/// with internal cavities, stepped facades, and 12 palette colors.
VoxelModel _buildBoardModel({int size = 48}) {
  const palette = <int>[
    0xFFE53935,
    0xFF1E88E5,
    0xFF43A047,
    0xFFFDD835,
    0xFF8E24AA,
    0xFFFB8C00,
    0xFF00ACC1,
    0xFFD81B60,
    0xFF3949AB,
    0xFF7CB342,
    0xFFF4511E,
    0xFF6D4C41,
  ];
  final model = VoxelModel(width: size, height: size, depth: size);
  final half = size / 2.0;
  for (var y = 0; y < size; y++) {
    for (var z = 0; z < size; z++) {
      for (var x = 0; x < size; x++) {
        final dx = (x + 0.5 - half) / half;
        final dy = (y + 0.5 - half) / half;
        final dz = (z + 0.5 - half) / half;
        final r2 = dx * dx + dy * dy + dz * dz;
        if (r2 > 0.92) continue;
        // Carve orthogonal tunnels to create realistic internal seams & caps.
        final tx = (x % 12) >= 4 && (x % 12) <= 7;
        final ty = (y % 12) >= 4 && (y % 12) <= 7;
        final tz = (z % 12) >= 4 && (z % 12) <= 7;
        if ((tx && ty) || (ty && tz) || (tx && tz)) continue;
        final color = palette[((x >> 2) + (y >> 2) * 3 + (z >> 2) * 5) % palette.length];
        model.setBlock(x, y, z, color);
      }
    }
  }
  return model;
}

List<ChunkKey> _occupiedRegions(VoxelModel model) {
  final set = <ChunkKey>{};
  for (final key in model.chunkKeys) {
    set.add((x: key.x >> 1, y: key.y >> 1, z: key.z >> 1));
  }
  final list = set.toList()
    ..sort(
      (a, b) => a.x != b.x
          ? a.x.compareTo(b.x)
          : a.y != b.y
          ? a.y.compareTo(b.y)
          : a.z.compareTo(b.z),
    );
  return list;
}

VoxelModel _cloneModel(VoxelModel source) =>
    VoxelModel(width: source.width, height: source.height, depth: source.depth)..copyFrom(source);

void main(List<String> args) {
  final jsonOut = args.contains('--json');
  final model = _buildBoardModel(size: 48);
  final regions = _occupiedRegions(model);
  final rng = math.Random(42);
  final results = <Map<String, Object>>[];

  // 1. Greedy Meshing (sharp, 12-byte face records)
  results.add(
    _measure('meshing.greedy_full_48', () {
      final mesher = VoxelMesher();
      var records = 0;
      for (final r in regions) {
        final parts = mesher.mesh(
          VoxelMeshJob(
            region: r,
            chunks: model.regionChunks(r, voxelRegionSize),
            width: model.width,
            height: model.height,
            depth: model.depth,
            rounded: false,
          ),
        );
        for (final p in parts) {
          records += p.records.length;
        }
      }
      return records;
    }),
  );

  // 2. Rounded Meshing (full)
  results.add(
    _measure('meshing.rounded_full_48', () {
      final mesher = VoxelMesher();
      var records = 0;
      for (final r in regions) {
        final parts = mesher.mesh(
          VoxelMeshJob(
            region: r,
            chunks: model.regionChunks(r, voxelRegionSize),
            width: model.width,
            height: model.height,
            depth: model.depth,
            rounded: true,
          ),
        );
        for (final p in parts) {
          records += p.records.length;
        }
      }
      return records;
    }),
  );

  // 3. Incremental single-cell removal remesh (warm cache, 32 edits)
  final allCells = model.blocks.toList();
  final editCells = [for (var i = 0; i < 32; i++) allCells[i * math.max(1, allCells.length ~/ 32)]];
  results.add(
    _measure(
      'meshing.incremental_32_removals',
      () {
        final working = _cloneModel(model);
        final mesher = VoxelMesher();
        for (final r in regions) {
          mesher.mesh(
            VoxelMeshJob(
              region: r,
              chunks: working.regionChunks(r, voxelRegionSize),
              width: working.width,
              height: working.height,
              depth: working.depth,
              rounded: true,
            ),
          );
        }
        var records = 0;
        for (final cell in editCells) {
          working.setBlock(cell.x, cell.y, cell.z, 0);
          final r = (x: cell.x >> 5, y: cell.y >> 5, z: cell.z >> 5);
          final parts = mesher.mesh(
            VoxelMeshJob(
              region: r,
              chunks: working.regionChunks(r, voxelRegionSize),
              width: working.width,
              height: working.height,
              depth: working.depth,
              rounded: true,
            ),
          );
          for (final p in parts) {
            records += p.records.length;
          }
        }
        return records;
      },
      warmup: 1,
      samples: 5,
    ),
  );

  // 4. VoxelMaskGrid greedy meshing + hierarchical raycast
  final maskGrid = VoxelMaskGrid(
    width: model.width,
    height: model.height,
    depth: model.depth,
    cells: model.blocks.map((b) => (x: b.x, y: b.y, z: b.z)),
  );
  results.add(
    _measure('mask_grid.greedy_mesh_48', () {
      final batches = meshMaskRegions(maskGrid);
      var count = 0;
      for (final b in batches) {
        for (final p in b.parts) {
          count += p.records.length;
        }
      }
      return count;
    }),
  );

  final maskRays = List.generate(256, (_) {
    final ox = -6.0 + rng.nextDouble() * 60.0;
    final oy = -6.0 + rng.nextDouble() * 60.0;
    final oz = -6.0 + rng.nextDouble() * 60.0;
    final tx = 24.0 + (rng.nextDouble() - 0.5) * 32.0;
    final ty = 24.0 + (rng.nextDouble() - 0.5) * 32.0;
    final tz = 24.0 + (rng.nextDouble() - 0.5) * 32.0;
    final dx = tx - ox, dy = ty - oy, dz = tz - oz;
    final inv = 1.0 / math.sqrt(dx * dx + dy * dy + dz * dz);
    return (ox: ox, oy: oy, oz: oz, dx: dx * inv, dy: dy * inv, dz: dz * inv);
  });

  results.add(
    _measure('mask_grid.raycast_256_rays', () {
      var hits = 0;
      for (final ray in maskRays) {
        if (maskGrid.raycast(ray.ox, ray.oy, ray.oz, ray.dx, ray.dy, ray.dz, maxDistance: 96.0) != null) {
          hits++;
        }
      }
      return hits;
    }),
  );

  // 5. VoxelRayIndex full build + 32 single-cell refresh
  results.add(
    _measure('ray_index.full_build_and_32_edits', () {
      final working = _cloneModel(model);
      final index = VoxelRayIndex(working);
      final cursor = index.query();
      var acc = 0;
      for (final key in working.chunkKeys) {
        acc += cursor.emptySpan(key.x * 16, key.y * 16, key.z * 16);
      }
      for (final cell in editCells) {
        working.setBlock(cell.x, cell.y, cell.z, 0);
        acc += index.query().emptySpan(cell.x, cell.y, cell.z);
      }
      return acc;
    }),
  );

  // 6. Rounded shape raycast (256 rays with VoxelRayIndex)
  final roundedShape = const VoxelBlockShape(cubeSize: 10, cubeCornerRadius: 2.0);
  final rayIndex = VoxelRayIndex(model);
  results.add(
    _measure('raycast.rounded_256_rays', () {
      var hits = 0;
      for (final ray in maskRays) {
        final hit = raycastVoxelShape(
          model,
          roundedShape,
          ray.ox,
          ray.oy,
          ray.oz,
          ray.dx,
          ray.dy,
          ray.dz,
          maxDistance: 96.0,
          index: rayIndex,
        );
        if (hit != null) hits++;
      }
      return hits;
    }),
  );

  // 7. VoxelAnalyticalShape + VoxelShapeBvh (box, boxes, roundedBox)
  final shapes = <VoxelAnalyticalShape>[];
  for (var i = 0; i < 96; i++) {
    final x = (i % 8) * 6.0;
    final y = ((i ~/ 8) % 4) * 6.0;
    final z = (i ~/ 32) * 6.0;
    final box = vm.Aabb3.minMax(vm.Vector3(x, y, z), vm.Vector3(x + 3.0, y + 3.0, z + 3.0));
    switch (i % 3) {
      case 0:
        shapes.add(VoxelAnalyticalShape.box(box));
      case 1:
        shapes.add(VoxelAnalyticalShape.roundedBox(box, 0.35));
      default:
        shapes.add(
          VoxelAnalyticalShape.boxes([
            vm.Aabb3.minMax(vm.Vector3(x, y, z), vm.Vector3(x + 1.5, y + 3.0, z + 3.0)),
            vm.Aabb3.minMax(vm.Vector3(x + 1.5, y, z + 1.0), vm.Vector3(x + 3.5, y + 3.0, z + 2.0)),
          ]),
        );
    }
  }
  final bvh = VoxelShapeBvh.shapes(shapes);
  final bvhRays = List.generate(512, (_) {
    final o = vm.Vector3(
      -4.0 + rng.nextDouble() * 56.0,
      -4.0 + rng.nextDouble() * 32.0,
      -4.0 + rng.nextDouble() * 26.0,
    );
    final t = vm.Vector3(rng.nextDouble() * 48.0, rng.nextDouble() * 24.0, rng.nextDouble() * 18.0);
    return (o: o, d: t - o);
  });

  results.add(
    _measure('analytical.bvh_obstructs_512_rays', () {
      var hits = 0;
      for (final ray in bvhRays) {
        if (bvh.obstructs(ray.o, ray.d)) hits++;
      }
      return hits;
    }),
  );

  // 8. Terrain Chunk Mesher (16×128×16 realistic world chunk with underground stone + surface + sky)
  final terrainTable = VoxelBlockTable([
    const VoxelBlockDef(shape: BlockShape.cube, solid: false, opaque: false, r: 0, g: 0, b: 0), // 0 air
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5), // 1 stone
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.4, g: 0.3, b: 0.2), // 2 dirt
    const VoxelBlockDef(shape: BlockShape.cube, solid: true, opaque: true, r: 0.3, g: 0.7, b: 0.2), // 3 grass
    const VoxelBlockDef(shape: BlockShape.cross, solid: false, opaque: false, r: 0.2, g: 0.6, b: 0.2), // 4 plant
  ]);
  final terrainMesher = terrainTable.mesher(lighting: true);
  final terrainChunk = Uint8List(ChunkSize.volume);
  for (var z = 0; z < ChunkSize.sizeZ; z++) {
    for (var x = 0; x < ChunkSize.sizeX; x++) {
      final h = 50 + ((x * 3 + z * 5) % 6);
      for (var y = 0; y < h - 2; y++) {
        terrainChunk[ChunkSize.index(x, y, z)] = 1;
      }
      terrainChunk[ChunkSize.index(x, h - 2, z)] = 2;
      terrainChunk[ChunkSize.index(x, h - 1, z)] = 2;
      terrainChunk[ChunkSize.index(x, h, z)] = 3;
      if ((x + z) % 7 == 0) terrainChunk[ChunkSize.index(x, h + 1, z)] = 4;
    }
  }
  final terrainRing = List<Uint8List?>.filled(9, terrainChunk);
  results.add(
    _measure('meshing.terrain_chunk_16x128x16', () {
      final mesh = terrainMesher.buildPacked(0, 0, terrainRing);
      return mesh.solidQuadCount + mesh.cutoutQuadCount;
    }),
  );

  // 9. Core & Codec (copy, compiled codec, snapshot codec)
  results.add(_measure('core.model_copy_48', () => _cloneModel(model).blockCount));
  final compiledBytes = VoxelCompiledCodec.encode(
    model,
    insertionOrder: model.chunkKeys.toList(),
    sourceSha256: '0' * 64,
  );
  results.add(_measure('codec.compiled_decode', () => VoxelCompiledCodec.decode(compiledBytes).blockCount));
  final chunkSnapshots = [for (final key in model.chunkKeys) VoxelSnapshotCodec.encode(model.chunkReader(key)!)];
  results.add(
    _measure('codec.snapshot_decode_all_chunks', () {
      var count = 0;
      for (final bytes in chunkSnapshots) {
        count += VoxelSnapshotCodec.decode(bytes).count;
      }
      return count;
    }),
  );

  // 10. VoxelBoxModel.arrays (24³ carved model)
  final boxBoard = _buildBoardModel(size: 24);
  final boxVoxels = <IVec3, vm.Vector3>{};
  for (final b in boxBoard.blocks) {
    boxVoxels[IVec3(b.x, b.y, b.z)] = vm.Vector3(
      ((b.color >> 16) & 0xFF) / 255.0,
      ((b.color >> 8) & 0xFF) / 255.0,
      (b.color & 0xFF) / 255.0,
    );
  }
  results.add(
    _measure('box_model.arrays_24', () {
      final arrays = VoxelBoxModel.arrays(boxVoxels, 1.0);
      return arrays?.faces ?? 0;
    }),
  );

  if (jsonOut) {
    stdout.writeln(const JsonEncoder.withIndent('  ').convert({'benchmarks': results}));
    return;
  }

  stdout.writeln(
    'voxel_engine benchmark suite (48³ carved model, ${model.blockCount} blocks, ${regions.length} regions)',
  );
  stdout.writeln('------------------------------------------------------------------------');
  stdout.writeln('${'Benchmark'.padRight(40)} ${'Median (µs)'.padLeft(12)} ${'P95 (µs)'.padLeft(12)}');
  stdout.writeln('------------------------------------------------------------------------');
  for (final r in results) {
    final name = (r['name'] as String).padRight(40);
    final med = (r['medianUs'] as double).toStringAsFixed(1).padLeft(12);
    final p95 = (r['p95Us'] as double).toStringAsFixed(1).padLeft(12);
    stdout.writeln('$name $med $p95');
  }
}
