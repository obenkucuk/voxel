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

/// Packed `(sky, block)` light sample for a cell, `0..15` each.
typedef CellLight = ({int sky, int block});

/// Alias for [VoxelShapeKind] matching open-world game code expectations.
typedef BlockShape = VoxelShapeKind;
