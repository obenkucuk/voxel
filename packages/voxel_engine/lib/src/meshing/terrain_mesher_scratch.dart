import 'dart:math' as math;
import 'dart:typed_data';

import '../core/chunk_size.dart';

/// Padding radius around the 16×16 center chunk in the 64×64 horizontal scratch slice.
const int terrainPad = 16;

/// Power-of-two 64×64 horizontal slice width with 1-cell sentinel walls at 0 and 49.
const int terrainPx = 64;
const int terrainPxShift = 6;
const int terrainLayerShift = 12; // 64 * 64 = 4096
const int terrainLayer = terrainPx * terrainPx;
const int terrainPadVolume = terrainLayer * ChunkSize.sizeY;
const int terrainLimitCell = (ChunkSize.sizeY - 1) << terrainLayerShift;
const int terrainSentinelId = 255;
const int terrainMaxLight = 15;
const int terrainShapeLiquid = 2;

/// Shift-addressed index into the 64×64×128 padded terrain scratch volume.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int terrainCellIndex(int x, int y, int z) => (x + 17) | ((z + 17) << terrainPxShift) | (y << terrainLayerShift);

/// Whether `(x, z)` lies outside the 48×48 padded neighbour patch.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
bool terrainOutside(int x, int z) =>
    x < -terrainPad || x >= ChunkSize.sizeX + terrainPad || z < -terrainPad || z >= ChunkSize.sizeZ + terrainPad;

/// 4-level ambient occlusion value (`0..3`) from two side neighbours and one corner.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int terrainAo(int side1, int side2, int corner) {
  if (side1 == 1 && side2 == 1) return 0;
  return 3 - (side1 + side2 + corner);
}

/// Deterministic per-cell colour multiplier (`0.93..1.07`) matching `terrain.frag`'s `VoxelTint()`.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
double terrainVoxelTint(int x, int y, int z) {
  var h = ((x * 73856093) & 0xFFFFFFFF) ^ ((y * 19349663) & 0xFFFFFFFF) ^ ((z * 83492791) & 0xFFFFFFFF);
  h ^= h >> 13;
  h = (h * 0x5bd1e995) & 0xFFFFFFFF;
  h ^= h >> 15;
  return 0.93 + (h % 1000) / 1000.0 * 0.14;
}

/// Converts an 8-bit sRGB channel (`0..255`) to linear light.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
double srgbByteToLinear(int c) {
  final s = c / 255.0;
  return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4).toDouble();
}

/// Growable uint32 buffer reused across chunk builds on a worker isolate.
final class TerrainQuadBuffer {
  Uint32List _data = Uint32List(4096 * 3);
  int length = 0;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void addQuad(int w0, int w1, int w2) {
    if (length + 3 > _data.length) {
      final grown = Uint32List(_data.length * 2);
      grown.setAll(0, _data);
      _data = grown;
    }
    _data[length] = w0;
    _data[length + 1] = w1;
    _data[length + 2] = w2;
    length += 3;
  }

  Uint32List take() => length == 0 ? Uint32List(0) : _data.sublist(0, length);

  void clear() => length = 0;
}

/// Isolate-local scratch buffers shared across terrain chunk builds so zero
/// large allocations happen per chunk.
final class TerrainMesherScratch {
  TerrainMesherScratch._({
    required this.blocks,
    required this.sky,
    required this.glow,
    required this.queue,
    required this.faces,
    required this.sliceActive,
    required this.visVisited,
    required this.visQueue,
  });

  static TerrainMesherScratch? _shared;

  /// Returns the isolate-local scratch singleton, initializing sentinel walls once.
  static TerrainMesherScratch shared() => _shared ??= _create();

  static TerrainMesherScratch _create() {
    final blocks = Uint8List(terrainPadVolume);
    for (var y = 0; y < ChunkSize.sizeY; y++) {
      final base = y << terrainLayerShift;
      blocks.fillRange(base, base + 50, terrainSentinelId);
      blocks.fillRange(base + 49 * terrainPx, base + 49 * terrainPx + 50, terrainSentinelId);
      for (var rz = 1; rz <= 48; rz++) {
        blocks[base + (rz << terrainPxShift)] = terrainSentinelId;
        blocks[base + (rz << terrainPxShift) + 49] = terrainSentinelId;
      }
    }
    return TerrainMesherScratch._(
      blocks: blocks,
      sky: Uint8List(terrainPadVolume),
      glow: Uint8List(terrainPadVolume),
      queue: Int32List(terrainPadVolume * 2),
      faces: [for (var f = 0; f < 6; f++) Int32List(ChunkSize.volume)],
      sliceActive: Uint8List(6 * ChunkSize.sizeY),
      visVisited: Uint32List(128),
      visQueue: Int16List(4096),
    );
  }

  final Uint8List blocks;
  final Uint8List sky;
  final Uint8List glow;
  final Int32List queue;
  final List<Int32List> faces;
  final Uint8List sliceActive;
  final Uint32List visVisited;
  final Int16List visQueue;
}
