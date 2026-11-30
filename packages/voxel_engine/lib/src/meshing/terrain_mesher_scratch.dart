import 'dart:math' as math;
import 'dart:typed_data';

import '../core/chunk_size.dart';

/// Padding radius around the 16×16 center chunk in the 64×64 horizontal scratch slice.
const int terrainPad = 16;

/// Power-of-two 64×64 horizontal slice width with 1-cell sentinel walls at 0 and 49.
const int terrainPx = 64;

/// Bit shift corresponding to [terrainPx] (`1 << 6 == 64`).
const int terrainPxShift = 6;

/// Bit shift corresponding to [terrainLayer] (`1 << 12 == 4096`).
const int terrainLayerShift = 12; // 64 * 64 = 4096

/// Number of cells in a single horizontal 64×64 scratch layer.
const int terrainLayer = terrainPx * terrainPx;

/// Total cell count of the 64×64×128 padded scratch volume.
const int terrainPadVolume = terrainLayer * ChunkSize.sizeY;

/// Starting index of the highest horizontal layer in the padded scratch volume.
const int terrainLimitCell = (ChunkSize.sizeY - 1) << terrainLayerShift;

/// Sentinel block ID placed along the scratch border walls to stop BFS reads.
const int terrainSentinelId = 255;

/// Maximum sky or block light level (`0..15`).
const int terrainMaxLight = 15;

/// Fixed capacity (131,072 entries = 512 KB) of the light BFS ring buffer queue.
const int terrainLightQueueCapacity = 131072;

/// Bitmask (`0x1FFFF`) for wrapping indices in [TerrainMesherScratch.queue].
const int terrainLightQueueMask = terrainLightQueueCapacity - 1;

/// Built-in block shape code for liquid cells.
const int terrainShapeLiquid = 2;

/// Section flag indicating a `16³` vertical section contains only air.
const int terrainSectionEmpty = 1;

/// Section flag indicating every cell in a `16³` vertical section is a
/// skippable opaque cube.
const int terrainSectionAllSkippableOpaque = 2;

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

/// 32-bit unsigned multiply split into 16-bit halves so intermediate products
/// remain exact on JS `double` (`< 2^53`) and match 64-bit native wraparound.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int _umul32(int a, int b) {
  final aLo = a & 0xFFFF;
  final aHi = (a >>> 16) & 0xFFFF;
  final bLo = b & 0xFFFF;
  final bHi = (b >>> 16) & 0xFFFF;
  return (aLo * bLo + (((aHi * bLo + aLo * bHi) & 0xFFFF) * 0x10000)) & 0xFFFFFFFF;
}

/// Deterministic per-cell colour multiplier (`0.93..1.07`) matching `terrain.frag`'s `VoxelTint()`.
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
double terrainVoxelTint(int x, int y, int z) {
  var h = _umul32(x, 73856093) ^ _umul32(y, 19349663) ^ _umul32(z, 83492791);
  h ^= h >>> 13;
  h = _umul32(h, 0x5bd1e995);
  h ^= h >>> 15;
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

  /// Number of `uint32` words currently stored in this buffer.
  int length = 0;

  /// Appends a 3-word (`w0`, `w1`, `w2`) packed quad record to this buffer.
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

  /// Returns an exact-length copy of the accumulated `uint32` quad words.
  Uint32List take() => length == 0 ? Uint32List(0) : _data.sublist(0, length);

  /// Resets [length] to zero without releasing the backing array.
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
    required this.inQueue,
    required this.faces,
    required this.sliceActive,
    required this.visVisited,
    required this.visQueue,
    required this.sectionFlags,
    required this.skyDropHeight,
    required this.skyBottom,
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
      queue: Int32List(terrainLightQueueCapacity),
      inQueue: Uint32List(terrainPadVolume >> 5),
      faces: [for (var f = 0; f < 6; f++) Int32List(ChunkSize.volume)],
      sliceActive: Uint8List(6 * ChunkSize.sizeY),
      visVisited: Uint32List(128),
      visQueue: Int16List(4096),
      sectionFlags: Uint8List(8),
      skyDropHeight: Uint8List(48 * 48),
      skyBottom: Uint8List(48 * 48),
    );
  }

  /// Padded 64×64×128 block ID volume including 1-cell sentinel walls.
  final Uint8List blocks;

  /// Padded 64×64×128 sky light volume (`0..15`).
  final Uint8List sky;

  /// Padded 64×64×128 block light volume (`0..15`).
  final Uint8List glow;

  /// Fixed-capacity ring buffer queue (131,072 entries = 512 KB) for light BFS propagation.
  final Int32List queue;

  /// Deduplication bitset (64 KB) for queued 64×64×128 light propagation cells.
  final Uint32List inQueue;

  /// Per-face-direction greedy merge key grids for the center chunk.
  final List<Int32List> faces;

  /// Flags marking which slices in [faces] contain at least one pending face.
  final Uint8List sliceActive;

  /// Bitset tracking visited cells during per-section visibility flood-fills.
  final Uint32List visVisited;

  /// BFS queue used by per-section visibility flood-fills.
  final Int16List visQueue;

  /// Per-section (`0..7`) summary bitflags such as [terrainSectionEmpty].
  final Uint8List sectionFlags;

  /// Per-column (`48 × 48`) `y + 1` of the highest sky-reducing block (`0` if clear).
  final Uint8List skyDropHeight;

  /// Per-column (`48 × 48`) lowest `y` where `sky > 1` after vertical drop (`128` if none).
  final Uint8List skyBottom;

  /// Highest Y layer written by the previous build on this shared scratch.
  int prevTopY = ChunkSize.sizeY - 1;
}
