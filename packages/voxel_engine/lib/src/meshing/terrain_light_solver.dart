import 'dart:math' as math;
import 'dart:typed_data';

import '../core/chunk_size.dart';
import 'terrain_mesher_scratch.dart';

/// Shift-addressed 64×64×128 sky-light and block-light BFS solver.
///
/// Horizontal bounds are enforced in one load by `opaque256[terrainSentinelId] == true`.
final class TerrainLightSolver {
  /// Creates a light solver configured with block opacity, shape, emission, and
  /// lighting enablement tables.
  TerrainLightSolver({required this.opaque256, required this.shape, required this.emission, required this.lighting});

  /// 256-entry opacity lookup table indexed by block ID.
  final List<bool> opaque256;

  /// Block shape code table indexed by block ID.
  final Uint8List shape;

  /// Block light emission levels (`0..15`) indexed by block ID.
  final Uint8List emission;

  /// Whether sky and block lighting propagation is enabled.
  final bool lighting;
  final List<int> _emitters = [];

  /// Solves sky and block light volumes in [scratch] up to [topY], clearing
  /// stale light up to [prevTopY] and optionally seeding all lit cells when
  /// [fullSkySeed] is `true`.
  void compute(TerrainMesherScratch scratch, {required int topY, required int prevTopY, required bool fullSkySeed}) {
    final blocks = scratch.blocks;
    final sky = scratch.sky;
    final glow = scratch.glow;
    final queue = scratch.queue;

    final clearLimit = math.max(topY, prevTopY);
    final clearEnd = (clearLimit + 1) << terrainLayerShift;
    glow.fillRange(0, clearEnd, 0);
    _emitters.clear();

    if (!lighting) {
      sky.fillRange(0, terrainPadVolume, terrainMaxLight);
      return;
    }

    final activeTop = fullSkySeed ? ChunkSize.sizeY - 1 : topY;
    final seedEnd = (activeTop + 1) << terrainLayerShift;
    sky.fillRange(0, seedEnd, 0);
    if (seedEnd < terrainPadVolume) {
      sky.fillRange(seedEnd, terrainPadVolume, terrainMaxLight);
    }

    var tail = 0;
    for (var z = -terrainPad; z < ChunkSize.sizeZ + terrainPad; z++) {
      for (var x = -terrainPad; x < ChunkSize.sizeX + terrainPad; x++) {
        var level = terrainMaxLight;
        for (var y = activeTop; y >= 0; y--) {
          final cell = terrainCellIndex(x, y, z);
          final id = blocks[cell];
          if (id != 0) {
            final e = id < emission.length ? emission[id] : 0;
            if (e > 0) {
              glow[cell] = e;
              _emitters.add(cell);
            }
            if (opaque256[id]) {
              level = 0;
              continue;
            }
            if (shape[id] == terrainShapeLiquid) level = math.max(0, level - 2);
          }
          sky[cell] = level;
          if (fullSkySeed && level > 1) queue[tail++] = cell;
        }
      }
    }

    if (!fullSkySeed) {
      const hiX = ChunkSize.sizeX + terrainPad - 1;
      const hiZ = ChunkSize.sizeZ + terrainPad - 1;
      for (var y = 0; y <= topY; y++) {
        for (var z = -terrainPad; z <= hiZ; z++) {
          var cell = terrainCellIndex(-terrainPad, y, z);
          for (var x = -terrainPad; x <= hiX; x++, cell++) {
            final level = sky[cell];
            if (level <= 1) continue;
            final need = level - 1;
            if ((x > -terrainPad && sky[cell - 1] < need) ||
                (x < hiX && sky[cell + 1] < need) ||
                (z > -terrainPad && sky[cell - terrainPx] < need) ||
                (z < hiZ && sky[cell + terrainPx] < need)) {
              queue[tail++] = cell;
            }
          }
        }
      }
    }

    _spread(blocks, sky, queue, tail);
    if (_emitters.isNotEmpty) {
      tail = 0;
      for (final c in _emitters) {
        queue[tail++] = c;
      }
      _spread(blocks, glow, queue, tail);
    }
  }

  void _spread(Uint8List blocks, Uint8List light, Int32List queue, int tail) {
    final opaque = opaque256;
    final shapes = shape;
    final queueCap = queue.length;
    for (var head = 0; head < tail; head++) {
      final cell = queue[head];
      final level = light[cell];
      if (level <= 1) continue;
      final dec1 = level - 1;

      // +X
      var n = cell + 1;
      var nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // -X
      n = cell - 1;
      nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // +Z
      n = cell + terrainPx;
      nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // -Z
      n = cell - terrainPx;
      nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // +Y
      if (cell < terrainLimitCell) {
        n = cell + terrainLayer;
        nid = blocks[n];
        if (!opaque[nid]) {
          final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
          if (light[n] < nextLevel) {
            light[n] = nextLevel;
            if (tail < queueCap) queue[tail++] = n;
          }
        }
      }
      // -Y
      if (cell >= terrainLayer) {
        n = cell - terrainLayer;
        nid = blocks[n];
        if (!opaque[nid]) {
          final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
          if (light[n] < nextLevel) {
            light[n] = nextLevel;
            if (tail < queueCap) queue[tail++] = n;
          }
        }
      }
    }
  }
}
