import 'dart:math' as math;
import 'dart:typed_data';

import '../core/chunk_size.dart';
import '../core/voxel_render_shape.dart';
import 'terrain_mesher_scratch.dart';
import 'terrain_quad_record.dart';

/// Lowered top height of a surface liquid cell with no matching liquid above.
const double terrainLiquidTop = VoxelShapeSpecs.liquidTopHeight;

/// Greedy merge key bit marking a lowered surface liquid face.
const int terrainKeyLowered = 1 << 24;

/// Greedy merge key bit routing a face to the liquid pass.
const int terrainKeyLiquid = 1 << 25;

/// Greedy merge key bit marking an occupied face entry.
const int terrainKeyPresent = 1 << 26;

/// Normal axis index (`0` = X, `1` = Y, `2` = Z) for each face `0..5`
/// (`+Y, -Y, +X, -X, +Z, -Z`).
const List<int> terrainNormalAxis = [1, 1, 0, 0, 2, 2];

/// Tangent U axis index for each face `0..5`.
const List<int> terrainUAxis = [0, 0, 2, 2, 0, 0];

/// Tangent V axis index for each face `0..5`.
const List<int> terrainVAxis = [2, 2, 1, 1, 1, 1];

/// Chunk dimensions along each axis `[X, Y, Z]`.
const List<int> terrainAxisSize = [ChunkSize.sizeX, ChunkSize.sizeY, ChunkSize.sizeZ];

/// Flat array index strides along each axis `[X, Y, Z]`.
const List<int> terrainAxisStride = [1, ChunkSize.sizeX * ChunkSize.sizeZ, ChunkSize.sizeX];

/// Corner offsets (`4 × xyz`) for each of the 6 unit-cube faces.
const List<int> terrainFaceVerts = [
  0, 1, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, // +Y
  0, 0, 0, 0, 0, 1, 1, 0, 1, 1, 0, 0, // -Y
  1, 0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, // +X
  0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, // -X
  0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, 1, // +Z
  0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, // -Z
];

/// Unit normal integer offsets (`6 × xyz`) for each face.
const List<int> terrainFaceOffsets = [0, 1, 0, 0, -1, 0, 1, 0, 0, -1, 0, 0, 0, 0, 1, 0, 0, -1];

/// Selects `(x, y, z)` component by `axis` (`0..2`).
@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int terrainAxis3(int axis, int x, int y, int z) => axis == 0 ? x : (axis == 1 ? y : z);

/// Mutable per-chunk accumulators reused across builds with zero allocation.
final class TerrainMeshStats {
  /// Number of vertices with non-maximal ambient occlusion (`ao < 3`).
  int aoVerts = 0;

  /// Minimum Y coordinate among all emitted quads in the current build.
  double minQuadY = double.infinity;

  /// Maximum Y coordinate among all emitted quads in the current build.
  double maxQuadY = double.negativeInfinity;

  /// Resets all accumulators to their initial empty state.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void reset() {
    aoVerts = 0;
    minQuadY = double.infinity;
    maxQuadY = double.negativeInfinity;
  }

  /// Expands [minQuadY] and [maxQuadY] to include the vertical range `[y0, y1]`.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void recordYBounds(double y0, double y1) {
    if (y0 < minQuadY) minQuadY = y0;
    if (y1 > maxQuadY) maxQuadY = y1;
  }
}

/// Precomputed `(face << 8) | aoBits` table indicating whether greedy merge is
/// valid along `u` (bit 0) and `v` (bit 1) without distorting AO interpolation.
final Uint8List terrainAoMergeMask = _buildAoMergeMask();

Uint8List _buildAoMergeMask() {
  final table = Uint8List(6 * 256);
  for (var f = 0; f < 6; f++) {
    final k = f * 12;
    final u = terrainUAxis[f];
    final v = terrainVAxis[f];
    for (var ao = 0; ao < 256; ao++) {
      bool merges(int axis, int other) {
        for (var i = 0; i < 4; i++) {
          for (var j = i + 1; j < 4; j++) {
            if (terrainFaceVerts[k + i * 3 + axis] == terrainFaceVerts[k + j * 3 + axis]) continue;
            if (terrainFaceVerts[k + i * 3 + other] != terrainFaceVerts[k + j * 3 + other]) continue;
            if (((ao >> (2 * i)) & 3) != ((ao >> (2 * j)) & 3)) return false;
          }
        }
        return true;
      }

      var mask = 0;
      if (merges(u, v)) mask |= 1;
      if (merges(v, u)) mask |= 2;
      table[(f << 8) | ao] = mask;
    }
  }
  return table;
}

/// Runs the 2D greedy merge pass across all active slices of the 6 face grids,
/// emitting packed 12-byte quads into [solid] or [liquid] and clearing consumed
/// face keys in place.
void mergeTerrainGreedyFaces({
  required List<Int32List> facesByDir,
  required Uint8List sliceActive,
  required Float32List palette,
  required TerrainQuadBuffer solid,
  required TerrainQuadBuffer liquid,
  required TerrainMeshStats stats,
  int maxY = ChunkSize.sizeY,
}) {
  final aoMaskTable = terrainAoMergeMask;
  const sizeY = ChunkSize.sizeY;
  final boundY = maxY.clamp(0, sizeY);

  for (var f = 0; f < 6; f++) {
    final faces = facesByDir[f];
    final n = terrainNormalAxis[f];
    final u = terrainUAxis[f];
    final v = terrainVAxis[f];
    final nw = n == 1 ? boundY : terrainAxisSize[n];
    final nu = terrainAxisSize[u];
    final nv = v == 1 ? boundY : terrainAxisSize[v];
    final su = terrainAxisStride[u];
    final sv = terrainAxisStride[v];
    final sn = terrainAxisStride[n];
    final aoTableBase = f << 8;
    final maxMergeV = math.min(nv, 64);

    for (var w = 0; w < nw; w++) {
      if (sliceActive[f * sizeY + w] == 0) continue;
      sliceActive[f * sizeY + w] = 0;
      for (var b = 0; b < nv; b++) {
        for (var a = 0; a < nu; a++) {
          final at = w * sn + b * sv + a * su;
          final key = faces[at];
          if (key == 0) continue;

          final aoBits = (key >> 16) & 255;
          final mergeMask = aoMaskTable[aoTableBase | aoBits];
          var width = 1;
          if ((mergeMask & 1) != 0) {
            while (a + width < nu && faces[at + width * su] == key) {
              width++;
            }
          }
          var height = 1;
          if ((key & terrainKeyLowered) == 0 && (mergeMask & 2) != 0) {
            final rowLimit = math.min(nv - b, maxMergeV);
            grow:
            while (height < rowLimit) {
              final row = at + height * sv;
              for (var i = 0; i < width; i++) {
                if (faces[row + i * su] != key) break grow;
              }
              height++;
            }
          }
          for (var j = 0; j < height; j++) {
            final row = at + j * sv;
            for (var i = 0; i < width; i++) {
              faces[row + i * su] = 0;
            }
          }
          final int cx, cy, cz;
          if (f < 2) {
            cx = a;
            cy = w;
            cz = b;
          } else if (f < 4) {
            cx = w;
            cy = b;
            cz = a;
          } else {
            cx = a;
            cy = b;
            cz = w;
          }
          _emitGreedyQuad(
            (key & terrainKeyLiquid) != 0 ? liquid : solid,
            palette,
            stats,
            f,
            key,
            cx,
            cy,
            cz,
            width,
            height,
          );
        }
      }
    }
  }
}

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
void _emitGreedyQuad(
  TerrainQuadBuffer out,
  Float32List palette,
  TerrainMeshStats stats,
  int f,
  int key,
  int x,
  int y,
  int z,
  int du,
  int dv,
) {
  final id = key & 0xFF;
  final ls = (key >> 8) & 15;
  final lb = (key >> 12) & 15;
  final ao0 = (key >> 16) & 3;
  final ao1 = (key >> 18) & 3;
  final ao2 = (key >> 20) & 3;
  final ao3 = (key >> 22) & 3;
  final lowered = (key & terrainKeyLowered) != 0;

  final r = palette[id * 4];
  final g = palette[id * 4 + 1];
  final b = palette[id * 4 + 2];
  final a = palette[id * 4 + 3];

  final spanY = f >= 2 ? dv : 1;
  final top = lowered ? terrainLiquidTop : 1.0;
  final yMax = y + (spanY - 1) + top;
  stats.recordYBounds(y.toDouble(), yMax);

  final packed = TerrainQuadRecord.packGreedy(
    x: x,
    y: y,
    z: z,
    du: du,
    dv: dv,
    face: f,
    skyLight: ls,
    blockLight: lb,
    ao0: ao0,
    ao1: ao1,
    ao2: ao2,
    ao3: ao3,
    r: r,
    g: g,
    b: b,
    a: a,
    lowered: lowered,
  );
  out.addQuad(packed.w0, packed.w1, packed.w2);
}
