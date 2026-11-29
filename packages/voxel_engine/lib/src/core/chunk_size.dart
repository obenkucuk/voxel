import 'voxel_render_shape.dart';

/// Column chunk geometry: `16 × 16` horizontal footprint by `128` cells tall,
/// indexed `x`-first within `z` within `y`.
abstract final class ChunkSize {
  /// Log2 of [sizeX] (`4`, for 16 cells).
  static const int shiftX = 4;

  /// Log2 of [sizeZ] (`4`, for 16 cells).
  static const int shiftZ = 4;

  /// Column chunk width along the X axis (`16` cells).
  static const int sizeX = 1 << shiftX;

  /// Column chunk depth along the Z axis (`16` cells).
  static const int sizeZ = 1 << shiftZ;

  /// Bitmask for wrapping local X coordinates into `0..15`.
  static const int maskX = sizeX - 1;

  /// Bitmask for wrapping local Z coordinates into `0..15`.
  static const int maskZ = sizeZ - 1;

  /// Column chunk height along the Y axis (`128` cells).
  static const int sizeY = 128;

  /// Total cell count in one column chunk (`32768`).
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

  /// Packs signed column chunk coordinates `([cx], [cz])` into a 52-bit integer key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkPos.fromCoords(int cx, int cz) => PackedChunkPos((cx + _bias) * _stride + (cz + _bias));

  /// Packs a [ChunkPos] record into a 52-bit integer key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkPos.fromPos(ChunkPos pos) => PackedChunkPos.fromCoords(pos.x, pos.z);

  /// Unpacked signed chunk X coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get x => (raw ~/ _stride) - _bias;

  /// Unpacked signed chunk Z coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get z => (raw % _stride) - _bias;

  /// Unpacks this key into a [ChunkPos] record.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  ChunkPos get toChunkPos => (x: x, z: z);
}

/// Packed `(sky, block)` light sample for a cell, `0..15` each.
typedef CellLight = ({int sky, int block});

/// Alias for [VoxelShapeKind] matching open-world game code expectations.
typedef BlockShape = VoxelShapeKind;
