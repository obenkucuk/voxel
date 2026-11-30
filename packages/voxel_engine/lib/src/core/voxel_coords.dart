import 'ivec3.dart';

/// Integer voxel cell coordinate `(x, y, z)`.
typedef VoxelCell = ({int x, int y, int z});

/// Integer chunk coordinate `(x, y, z)` in 16-cell chunk space.
typedef ChunkKey = ({int x, int y, int z});

/// A streaming column chunk position `(cx, cz)` in chunks.
typedef ChunkPos = ({int x, int z});

/// Zero-cost 51-bit packed chunk coordinate key (17 bits/axis, safe on both
/// native 64-bit ints and JavaScript 53-bit numbers; up to 2M cells per axis).
/// Supports non-negative chunk/region coordinates in `[0, 131071]`.
extension type const PackedChunkKey(int raw) {
  static const _stride = 131072; // 1 << 17
  static const _strideSq = _stride * _stride;

  /// Packs non-negative chunk coordinates `([cx], [cy], [cz])` into a 51-bit key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkKey.fromCoords(int cx, int cy, int cz) => PackedChunkKey(cx + (cy + cz * _stride) * _stride);

  /// Packs a [ChunkKey] record into a 51-bit key.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  factory PackedChunkKey.fromKey(ChunkKey key) => PackedChunkKey.fromCoords(key.x, key.y, key.z);

  /// Unpacked chunk X coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get x => raw % _stride;

  /// Unpacked chunk Y coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get y => (raw ~/ _stride) % _stride;

  /// Unpacked chunk Z coordinate.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get z => raw ~/ _strideSq;

  /// Unpacks this key into a [ChunkKey] record.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  ChunkKey get toChunkKey => (x: x, y: y, z: z);
}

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

/// Zero-cost type-safe integer cell coordinate `(x, y, z)`.
extension type const CellCoord(VoxelCell raw) {
  /// Constructs a [CellCoord] from integer coordinates `([x], [y], [z])`.
  const CellCoord.xyz(int x, int y, int z) : raw = (x: x, y: y, z: z);

  /// X cell coordinate.
  int get x => raw.x;

  /// Y cell coordinate.
  int get y => raw.y;

  /// Z cell coordinate.
  int get z => raw.z;

  /// Enclosing `16³` [ChunkCoord] via arithmetic shift.
  ChunkCoord get toChunk => ChunkCoord.xyz(x >> 4, y >> 4, z >> 4);

  /// Enclosing `32³` [RegionCoord] via arithmetic shift.
  RegionCoord get toRegion => RegionCoord.xyz(x >> 5, y >> 5, z >> 5);

  /// Packed 12-bit chunk-local cell index (`0..4095`).
  int get localIndex => (x & 15) | ((z & 15) << 4) | ((y & 15) << 8);

  /// Converts this cell coordinate into an [IVec3].
  IVec3 get toIVec3 => IVec3(x, y, z);
}

/// Zero-cost type-safe `16³` chunk coordinate `(x, y, z)`.
extension type const ChunkCoord(ChunkKey raw) {
  /// Constructs a [ChunkCoord] from chunk coordinates `([x], [y], [z])`.
  const ChunkCoord.xyz(int x, int y, int z) : raw = (x: x, y: y, z: z);

  /// Chunk X coordinate.
  int get x => raw.x;

  /// Chunk Y coordinate.
  int get y => raw.y;

  /// Chunk Z coordinate.
  int get z => raw.z;

  /// Non-negative 51-bit packed chunk key.
  PackedChunkKey get packed => PackedChunkKey.fromCoords(x, y, z);

  /// Enclosing `32³` (`2×2×2` chunks) [RegionCoord].
  RegionCoord get toRegion => RegionCoord.xyz(x >> 1, y >> 1, z >> 1);

  /// Minimum cell coordinate `(x << 4, y << 4, z << 4)` inside this chunk.
  CellCoord get originCell => CellCoord.xyz(x << 4, y << 4, z << 4);
}

/// Zero-cost type-safe `32³` mesh region coordinate `(x, y, z)`.
extension type const RegionCoord(ChunkKey raw) {
  /// Constructs a [RegionCoord] from region coordinates `([x], [y], [z])`.
  const RegionCoord.xyz(int x, int y, int z) : raw = (x: x, y: y, z: z);

  /// Region X coordinate.
  int get x => raw.x;

  /// Region Y coordinate.
  int get y => raw.y;

  /// Region Z coordinate.
  int get z => raw.z;

  /// Non-negative 51-bit packed region key.
  PackedChunkKey get packed => PackedChunkKey.fromCoords(x, y, z);

  /// Minimum `16³` chunk coordinate `(x << 1, y << 1, z << 1)` inside this region.
  ChunkCoord get originChunk => ChunkCoord.xyz(x << 1, y << 1, z << 1);

  /// Minimum cell coordinate `(x << 5, y << 5, z << 5)` inside this region.
  CellCoord get originCell => CellCoord.xyz(x << 5, y << 5, z << 5);
}

/// Bridges [IVec3] instances to [VoxelCell] and [CellCoord].
extension IVec3CoordBridge on IVec3 {
  /// Converts this [IVec3] to a [VoxelCell] record.
  VoxelCell get toCell => (x: x, y: y, z: z);

  /// Converts this [IVec3] to a [CellCoord].
  CellCoord get toCellCoord => CellCoord.xyz(x, y, z);
}
