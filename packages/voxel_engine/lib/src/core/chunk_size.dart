import 'voxel_render_shape.dart';

/// Column chunk geometry: `16 × 16` horizontal footprint by `128` cells tall,
/// indexed `x`-first within `z` within `y`.
abstract final class ChunkSize {
  static const int shiftX = 4;
  static const int shiftZ = 4;
  static const int sizeX = 1 << shiftX;
  static const int sizeZ = 1 << shiftZ;
  static const int maskX = sizeX - 1;
  static const int maskZ = sizeZ - 1;
  static const int sizeY = 128;
  static const int volume = sizeX * sizeZ * sizeY;

  /// Packed byte offset of chunk-local cell `([x], [y], [z])`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int index(int x, int y, int z) => x + sizeX * (z + sizeZ * y);
}

/// A streaming column chunk position `(cx, cz)` in chunks.
typedef ChunkPos = ({int x, int z});

/// Zero-cost 52-bit JS-safe packed 2D column chunk key (`[-33554432, 33554431]`/axis).
extension type const PackedChunkPos(int raw) {
  static const int _bias = 0x2000000; // 1 << 25
  static const int _stride = 0x4000000; // 1 << 26

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkPos.fromCoords(int cx, int cz) => PackedChunkPos((cx + _bias) * _stride + (cz + _bias));

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkPos.fromPos(ChunkPos pos) => PackedChunkPos.fromCoords(pos.x, pos.z);

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get x => (raw ~/ _stride) - _bias;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get z => (raw % _stride) - _bias;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  ChunkPos get toChunkPos => (x: x, z: z);
}

/// Packed `(sky, block)` light sample for a cell, `0..15` each.
typedef CellLight = ({int sky, int block});

/// Alias for [VoxelShapeKind] matching open-world game code expectations.
typedef BlockShape = VoxelShapeKind;
