import 'dart:math' as math;
import 'dart:typed_data';

import '../core/chunk_size.dart';
import 'terrain_mesher_scratch.dart';

/// Shift-addressed 64×64×128 sky-light and block-light BFS solver.
///
/// Horizontal bounds are enforced in one load by `opaque256[terrainSentinelId] != 0`.
final class TerrainLightSolver {
  /// Creates a light solver configured with block opacity, shape, emission, and
  /// lighting enablement tables.
  TerrainLightSolver({required this.opaque256, required this.shape, required this.emission, required this.lighting})
    : _hasAnyEmitters = _detectEmitters(emission);

  static const int _queueCapacity = terrainLightQueueCapacity;
  static const int _queueMask = terrainLightQueueMask;

  static bool _detectEmitters(Uint8List emission) {
    for (var i = 1; i < emission.length; i++) {
      if (emission[i] > 0) return true;
    }
    return false;
  }

  /// 256-entry unboxed opacity lookup table (`1` = opaque, `0` = transparent)
  /// indexed by block ID.
  final Uint8List opaque256;

  /// Block shape code table indexed by block ID.
  final Uint8List shape;

  /// Block light emission levels (`0..15`) indexed by block ID.
  final Uint8List emission;

  /// Whether sky and block lighting propagation is enabled.
  final bool lighting;
  final bool _hasAnyEmitters;
  final List<int> _emitters = [];

  /// Solves sky and block light volumes in [scratch] up to [topY], clearing
  /// stale light up to [prevTopY] and optionally seeding all lit cells when
  /// [fullSkySeed] is `true`.
  void compute(TerrainMesherScratch scratch, {required int topY, required int prevTopY, required bool fullSkySeed}) {
    final blocks = scratch.blocks;
    final sky = scratch.sky;
    final glow = scratch.glow;
    final queue = scratch.queue;
    final inQueue = scratch.inQueue;
    final dropHeight = scratch.skyDropHeight;
    final skyBottom = scratch.skyBottom;

    final clearLimit = math.max(topY, prevTopY);
    final clearEnd = (clearLimit + 1) << terrainLayerShift;
    glow.fillRange(0, clearEnd, 0);
    _emitters.clear();

    if (!lighting) {
      sky.fillRange(0, terrainPadVolume, terrainMaxLight);
      return;
    }

    inQueue.fillRange(0, clearEnd >> 5, 0);

    final activeTop = fullSkySeed ? ChunkSize.sizeY - 1 : topY;
    final seedEnd = (activeTop + 1) << terrainLayerShift;
    sky.fillRange(0, seedEnd, 0);
    if (seedEnd < terrainPadVolume) {
      sky.fillRange(seedEnd, terrainPadVolume, terrainMaxLight);
    }

    var tail = 0;
    final hasEmitters = _hasAnyEmitters;
    const strideY = terrainLayer;
    var col = 0;
    for (var z = -terrainPad; z < ChunkSize.sizeZ + terrainPad; z++) {
      for (var x = -terrainPad; x < ChunkSize.sizeX + terrainPad; x++, col++) {
        var level = terrainMaxLight;
        var dropPlus1 = 0;
        var lowestLit = ChunkSize.sizeY;
        var cell = terrainCellIndex(x, activeTop, z);
        for (var y = activeTop; y >= 0; y--, cell -= strideY) {
          final id = blocks[cell];
          if (id != 0) {
            if (hasEmitters) {
              final e = id < emission.length ? emission[id] : 0;
              if (e > 0) {
                glow[cell] = e;
                _emitters.add(cell);
              }
            }
            if (opaque256[id] != 0) {
              if (dropPlus1 == 0) dropPlus1 = y + 1;
              level = 0;
              if (!hasEmitters) break;
              continue;
            }
            if (shape[id] == terrainShapeLiquid) {
              if (dropPlus1 == 0) dropPlus1 = y + 1;
              level = math.max(0, level - 2);
            }
          }
          if (level > 0) {
            sky[cell] = level;
            if (level > 1) {
              lowestLit = y;
            }
          }
        }
        dropHeight[col] = dropPlus1;
        skyBottom[col] = lowestLit;
      }
    }

    if (fullSkySeed) {
      for (var z = -terrainPad; z < ChunkSize.sizeZ + terrainPad; z++) {
        for (var x = -terrainPad; x < ChunkSize.sizeX + terrainPad; x++) {
          var cell = terrainCellIndex(x, activeTop, z);
          for (var y = activeTop; y >= 0; y--, cell -= strideY) {
            if (sky[cell] > 1) {
              if (tail >= _queueCapacity) {
                tail = _spread(blocks, sky, queue, inQueue, tail);
              }
              tail = _enqueueSeed(queue, inQueue, tail, cell);
            }
          }
        }
      }
    } else {
      // Only cells in `[skyBottom[c], max(dropHeight[c], 4 neighbours) - 1]`
      // can have `sky > 1` AND a horizontal neighbour with `sky < level - 1`.
      var cIdx = 0;
      for (var rz = 0; rz < 48; rz++) {
        final z = rz - terrainPad;
        for (var rx = 0; rx < 48; rx++, cIdx++) {
          var maxDrop = dropHeight[cIdx];
          if (rx > 0 && dropHeight[cIdx - 1] > maxDrop) maxDrop = dropHeight[cIdx - 1];
          if (rx < 47 && dropHeight[cIdx + 1] > maxDrop) maxDrop = dropHeight[cIdx + 1];
          if (rz > 0 && dropHeight[cIdx - 48] > maxDrop) maxDrop = dropHeight[cIdx - 48];
          if (rz < 47 && dropHeight[cIdx + 48] > maxDrop) maxDrop = dropHeight[cIdx + 48];
          if (maxDrop == 0) continue;

          final scanBottom = skyBottom[cIdx];
          var scanTop = maxDrop - 1;
          if (scanTop > topY) scanTop = topY;
          if (scanBottom > scanTop) continue;

          var cell = terrainCellIndex(rx - terrainPad, scanBottom, z);
          for (var y = scanBottom; y <= scanTop; y++, cell += strideY) {
            final level = sky[cell];
            if (level <= 1) continue;
            final need = level - 1;
            if ((rx > 0 && sky[cell - 1] < need) ||
                (rx < 47 && sky[cell + 1] < need) ||
                (rz > 0 && sky[cell - terrainPx] < need) ||
                (rz < 47 && sky[cell + terrainPx] < need)) {
              if (tail >= _queueCapacity) {
                tail = _spread(blocks, sky, queue, inQueue, tail);
              }
              tail = _enqueueSeed(queue, inQueue, tail, cell);
            }
          }
        }
      }
    }

    tail = _spread(blocks, sky, queue, inQueue, tail);
    if (_emitters.isNotEmpty) {
      for (final c in _emitters) {
        if (tail >= _queueCapacity) {
          tail = _spread(blocks, glow, queue, inQueue, tail);
        }
        tail = _enqueueSeed(queue, inQueue, tail, c);
      }
      _spread(blocks, glow, queue, inQueue, tail);
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int _enqueueSeed(Int32List queue, Uint32List inQueue, int tail, int cell) {
    final w = cell >> 5;
    final bit = 1 << (cell & 31);
    if ((inQueue[w] & bit) == 0) {
      inQueue[w] |= bit;
      queue[tail & _queueMask] = cell;
      tail++;
    }
    return tail;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int _propagate(
    Uint8List blocks,
    Uint8List light,
    Uint8List opaque,
    Uint8List shapes,
    Int32List queue,
    Uint32List inQueue,
    int head,
    int tail,
    int n,
    int level,
    int dec1,
  ) {
    final nid = blocks[n];
    if (opaque[nid] == 0) {
      final nextLevel = shapes[nid] == terrainShapeLiquid ? level - 2 : dec1;
      if (light[n] < nextLevel) {
        light[n] = nextLevel;
        final w = n >> 5;
        final bit = 1 << (n & 31);
        if ((inQueue[w] & bit) == 0 && (tail - head) < _queueCapacity) {
          inQueue[w] |= bit;
          queue[tail & _queueMask] = n;
          tail++;
        }
      }
    }
    return tail;
  }

  int _spread(Uint8List blocks, Uint8List light, Int32List queue, Uint32List inQueue, int tail) {
    final opaque = opaque256;
    final shapes = shape;
    var head = 0;
    while (head < tail) {
      final cell = queue[head & _queueMask];
      head++;
      inQueue[cell >> 5] &= ~(1 << (cell & 31));
      final level = light[cell];
      if (level <= 1) continue;
      final dec1 = level - 1;

      tail = _propagate(blocks, light, opaque, shapes, queue, inQueue, head, tail, cell + 1, level, dec1);
      tail = _propagate(blocks, light, opaque, shapes, queue, inQueue, head, tail, cell - 1, level, dec1);
      tail = _propagate(blocks, light, opaque, shapes, queue, inQueue, head, tail, cell + terrainPx, level, dec1);
      tail = _propagate(blocks, light, opaque, shapes, queue, inQueue, head, tail, cell - terrainPx, level, dec1);
      if (cell < terrainLimitCell) {
        tail = _propagate(blocks, light, opaque, shapes, queue, inQueue, head, tail, cell + terrainLayer, level, dec1);
      }
      if (cell >= terrainLayer) {
        tail = _propagate(blocks, light, opaque, shapes, queue, inQueue, head, tail, cell - terrainLayer, level, dec1);
      }
    }
    return 0;
  }
}
