import 'dart:typed_data';

import '../core/voxel_block_table.dart';
import '../core/voxel_model.dart';

/// Compact immutable stamped structure in object-local coordinates `(0..width-1,
/// 0..height-1, 0..depth-1)`.
///
/// Used both for procedural worldgen stamps (trees, houses, huts, dungeons, ruins)
/// and game-level voxel templates (gates, keys, snake segments, blockers) that can
/// be stamped into either a [VoxelQuery] world or raw column byte arrays.
final class VoxelPrefab {
  /// Creates a prefab from explicit local-space [cells] and bounding dimensions.
  VoxelPrefab.fromCells({
    required this.width,
    required this.height,
    required this.depth,
    required Iterable<({int x, int y, int z, int value})> cells,
    this.anchorX = 0,
    this.anchorY = 0,
    this.anchorZ = 0,
  }) : assert(width > 0 && height > 0 && depth > 0),
       _cells = _packCells(width, height, depth, cells);

  /// Captures all non-zero cells from a bounded [VoxelModel].
  factory VoxelPrefab.fromModel(VoxelModel model, {int anchorX = 0, int anchorY = 0, int anchorZ = 0}) {
    final entries = <({int x, int y, int z, int value})>[];
    for (final entry in model.blocks) {
      entries.add((x: entry.x, y: entry.y, z: entry.z, value: entry.color));
    }
    return VoxelPrefab.fromCells(
      width: model.width,
      height: model.height,
      depth: model.depth,
      cells: entries,
      anchorX: anchorX,
      anchorY: anchorY,
      anchorZ: anchorZ,
    );
  }

  /// Prefab extent along the X axis in cells.
  final int width;

  /// Prefab extent along the Y axis in cells.
  final int height;

  /// Prefab extent along the Z axis in cells.
  final int depth;

  /// Local X offset aligned with the world placement origin.
  final int anchorX;

  /// Local Y offset aligned with the world placement origin.
  final int anchorY;

  /// Local Z offset aligned with the world placement origin.
  final int anchorZ;

  // Dense or sparse storage could be used; a flat Uint32List of local
  // coordinates? Better: store packed parallel arrays (x, y, z, value) of
  // non-zero cells so sparse trees/ruins iterate only occupied cells with zero
  // Map allocation per lookup.
  final ({Uint16List xs, Uint16List ys, Uint16List zs, Uint32List values}) _cells;

  /// Number of occupied non-zero cells in this prefab.
  int get cellCount => _cells.values.length;

  /// Invokes [visit] for each occupied cell falling inside `[minX..maxX] × [minY..maxY] × [minZ..maxZ]`
  /// when placed at world `(originX, originY, originZ)`.
  void visitInBounds({
    required int originX,
    required int originY,
    required int originZ,
    required int minX,
    required int maxX,
    required int minY,
    required int maxY,
    required int minZ,
    required int maxZ,
    required void Function(int wx, int wy, int wz, int value) visit,
  }) {
    final baseX = originX - anchorX;
    final baseY = originY - anchorY;
    final baseZ = originZ - anchorZ;
    if (baseX + width <= minX ||
        baseX > maxX ||
        baseZ + depth <= minZ ||
        baseZ > maxZ ||
        baseY + height <= minY ||
        baseY > maxY) {
      return;
    }
    final xs = _cells.xs;
    final ys = _cells.ys;
    final zs = _cells.zs;
    final values = _cells.values;
    for (var i = 0; i < values.length; i++) {
      final wx = baseX + xs[i];
      if (wx < minX || wx > maxX) continue;
      final wz = baseZ + zs[i];
      if (wz < minZ || wz > maxZ) continue;
      final wy = baseY + ys[i];
      if (wy < minY || wy > maxY) continue;
      visit(wx, wy, wz, values[i]);
    }
  }

  /// Stamps every occupied cell relative to world anchor `([originX], [originY],
  /// [originZ])` into [world] via [setBlock].
  ///
  /// When [overwrite] is `false`, existing non-zero cells are preserved.
  int stampIntoWorld(
    VoxelQuery world,
    void Function(int x, int y, int z, int blockId) setBlock,
    int originX,
    int originY,
    int originZ, {
    bool overwrite = true,
  }) {
    final baseX = originX - anchorX;
    final baseY = originY - anchorY;
    final baseZ = originZ - anchorZ;
    final xs = _cells.xs;
    final ys = _cells.ys;
    final zs = _cells.zs;
    final values = _cells.values;
    var written = 0;
    for (var i = 0; i < values.length; i++) {
      final wx = baseX + xs[i];
      final wy = baseY + ys[i];
      final wz = baseZ + zs[i];
      final existing = world.getBlockXYZ(wx, wy, wz);
      if (!overwrite && existing != 0) continue;
      final next = values[i];
      if (existing != next) {
        setBlock(wx, wy, wz, next);
        written++;
      }
    }
    return written;
  }

  /// AABB-clipped direct stamp into one chunk column (`[columnCx], [columnCz]`)
  /// backed by raw byte array [columnBytes] (`16 × height × 16` in `x + 16*(z + 16*y)` order).
  ///
  /// Cells outside the column's `[16×16]` footprint or `[0, columnHeight)` Y span
  /// are skipped cleanly with zero overflow even on negative coordinates.
  int stampIntoColumnBytes(
    Uint8List columnBytes, {
    required int columnCx,
    required int columnCz,
    required int originX,
    required int originY,
    required int originZ,
    int columnHeight = 128,
    bool overwrite = true,
  }) {
    final baseX = originX - anchorX;
    final baseY = originY - anchorY;
    final baseZ = originZ - anchorZ;
    final colX0 = columnCx * 16;
    final colZ0 = columnCz * 16;
    final colX1 = colX0 + 16;
    final colZ1 = colZ0 + 16;

    // Fast AABB reject before iterating cells.
    if (baseX + width <= colX0 ||
        baseX >= colX1 ||
        baseZ + depth <= colZ0 ||
        baseZ >= colZ1 ||
        baseY + height <= 0 ||
        baseY >= columnHeight) {
      return 0;
    }

    final xs = _cells.xs;
    final ys = _cells.ys;
    final zs = _cells.zs;
    final values = _cells.values;
    var written = 0;
    for (var i = 0; i < values.length; i++) {
      final wx = baseX + xs[i];
      if (wx < colX0 || wx >= colX1) continue;
      final wz = baseZ + zs[i];
      if (wz < colZ0 || wz >= colZ1) continue;
      final wy = baseY + ys[i];
      if (wy < 0 || wy >= columnHeight) continue;
      final index = (wx & 15) + 16 * ((wz & 15) + 16 * wy);
      if (!overwrite && columnBytes[index] != 0) continue;
      final value = values[i] & 0xFF;
      if (value != 0 && columnBytes[index] != value) {
        columnBytes[index] = value;
        written++;
      }
    }
    return written;
  }

  static ({Uint16List xs, Uint16List ys, Uint16List zs, Uint32List values}) _packCells(
    int width,
    int height,
    int depth,
    Iterable<({int x, int y, int z, int value})> cells,
  ) {
    final xs = <int>[];
    final ys = <int>[];
    final zs = <int>[];
    final values = <int>[];
    for (final cell in cells) {
      if (cell.value == 0) continue;
      if (cell.x < 0 || cell.x >= width || cell.y < 0 || cell.y >= height || cell.z < 0 || cell.z >= depth) {
        throw RangeError('Prefab cell (${cell.x}, ${cell.y}, ${cell.z}) outside ($width, $height, $depth).');
      }
      xs.add(cell.x);
      ys.add(cell.y);
      zs.add(cell.z);
      values.add(cell.value);
    }
    return (
      xs: Uint16List.fromList(xs),
      ys: Uint16List.fromList(ys),
      zs: Uint16List.fromList(zs),
      values: Uint32List.fromList(values),
    );
  }
}
