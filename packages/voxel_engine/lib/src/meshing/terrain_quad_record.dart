import 'dart:math' as math;
import 'dart:typed_data';

import '../core/chunk_size.dart';
import '../core/voxel_render_shape.dart';

/// Vertex-colored, indexed triangle surface in chunk/region-local coordinates.
///
/// Maintained as an explicit conversion target (`TerrainChunkMesh.toChunkMeshResult()`)
/// for tools/tests inspecting unpacked float arrays; GPU rendering consumes the
/// compact 12-byte [Uint32List] quad buffers directly.
class MeshSurface {
  /// Creates an unpacked triangle surface from vertex attribute arrays and
  /// triangle [indices].
  MeshSurface(this.positions, this.normals, this.colors, this.light, this.indices);

  /// Packed `(x, y, z)` vertex positions (3 floats per vertex).
  final Float32List positions;

  /// Packed `(nx, ny, nz)` vertex normals (3 floats per vertex).
  final Float32List normals;

  /// Packed linear `(r, g, b, a)` vertex colors (4 floats per vertex).
  final Float32List colors;

  /// Packed `(skyLight, blockLight)` normalized light pairs (2 floats per vertex).
  final Float32List light;

  /// Triangle vertex indices (6 indices per quad).
  final Int32List indices;

  /// Total number of vertices in this surface.
  int get vertexCount => positions.length ~/ 3;

  /// Total number of quad faces in this surface.
  int get faceCount => indices.length ~/ 6;

  /// Whether this surface contains no vertices.
  bool get isEmpty => positions.isEmpty;
}

/// Legacy unpacked mesh output produced by `ChunkMesher.build` /
/// [TerrainChunkMesh.toChunkMeshResult].
class ChunkMeshResult {
  /// Creates an unpacked chunk mesh result with four render passes and light
  /// volumes.
  ChunkMeshResult(
    this.solid,
    this.liquid,
    this.cutout,
    this.glow, {
    required this.sky,
    required this.block,
    this.aoVerts = 0,
    this.ms = 0.0,
  });

  /// Opaque and sub-box lit surface geometry.
  final MeshSurface solid;

  /// Translucent and liquid surface geometry.
  final MeshSurface liquid;

  /// Double-sided foliage cutout surface geometry.
  final MeshSurface cutout;

  /// Unlit self-emissive surface geometry.
  final MeshSurface glow;

  /// Chunk sky light volume (`32768` bytes, `0..15`).
  final Uint8List sky;

  /// Chunk block light volume (`32768` bytes, `0..15`).
  final Uint8List block;

  /// Number of vertices with non-maximal ambient occlusion (`ao < 3`).
  final int aoVerts;

  /// Elapsed meshing time in milliseconds.
  final double ms;

  /// Total number of quad faces across all four passes.
  int get faces => solid.faceCount + liquid.faceCount + cutout.faceCount + glow.faceCount;
}

/// Compact 12-byte-per-quad mesh output and per-section visibility set for one
/// `16 × 128 × 16` chunk column.
///
/// Each quad is 3 `uint32` words matching [TerrainQuadRecord] and
/// `terrain_instanced.vert`.
final class TerrainChunkMesh implements ChunkMeshResult {
  /// Creates a packed terrain chunk mesh with quad buffers, light volumes,
  /// per-section visibility masks, and vertical bounds.
  TerrainChunkMesh(
    this.solidQuads,
    this.liquidQuads,
    this.cutoutQuads,
    this.glowQuads, {
    required this.sky,
    required this.block,
    required this.sectionVisibility,
    required this.minY,
    required this.maxY,
    this.aoVerts = 0,
    this.ms = 0.0,
  }) : assert(sectionVisibility.length == 8);

  /// 3 `uint32` words per quad for opaque/cut-box lit surfaces.
  final Uint32List solidQuads;

  /// 3 `uint32` words per quad for blended liquid and translucent surfaces.
  final Uint32List liquidQuads;

  /// 3 `uint32` words per quad for double-sided foliage surfaces.
  final Uint32List cutoutQuads;

  /// 3 `uint32` words per quad for self-emissive unlit surfaces.
  final Uint32List glowQuads;

  MeshSurface? _solidCache;
  MeshSurface? _liquidCache;
  MeshSurface? _cutoutCache;
  MeshSurface? _glowCache;

  @override
  MeshSurface get solid => _solidCache ??= TerrainQuadRecord.decodeSurface(solidQuads);

  @override
  MeshSurface get liquid => _liquidCache ??= TerrainQuadRecord.decodeSurface(liquidQuads);

  @override
  MeshSurface get cutout => _cutoutCache ??= TerrainQuadRecord.decodeSurface(cutoutQuads);

  @override
  MeshSurface get glow => _glowCache ??= TerrainQuadRecord.decodeSurface(glowQuads);

  /// Chunk sky light volume (`32768` bytes, `0..15`).
  @override
  final Uint8List sky;

  /// Chunk block light volume (`32768` bytes, `0..15`).
  @override
  final Uint8List block;

  /// Eight `15`-bit face-connectivity masks (Tommaso Checchi cave culling),
  /// one per `16³` vertical section (`sy = 0..7`).
  final Uint16List sectionVisibility;

  /// Minimum Y coordinate among all quads in this chunk.
  final double minY;

  /// Maximum Y coordinate among all quads in this chunk.
  final double maxY;
  @override
  final int aoVerts;
  @override
  final double ms;

  /// Number of packed quads in [solidQuads].
  int get solidQuadCount => solidQuads.length ~/ 3;

  /// Number of packed quads in [liquidQuads].
  int get liquidQuadCount => liquidQuads.length ~/ 3;

  /// Number of packed quads in [cutoutQuads].
  int get cutoutQuadCount => cutoutQuads.length ~/ 3;

  /// Number of packed quads in [glowQuads].
  int get glowQuadCount => glowQuads.length ~/ 3;
  @override
  int get faces => solidQuadCount + liquidQuadCount + cutoutQuadCount + glowQuadCount;

  /// Decodes all four 12-byte quad streams into unpacked float vertex arrays.
  ChunkMeshResult toChunkMeshResult() =>
      ChunkMeshResult(solid, liquid, cutout, glow, sky: sky, block: block, aoVerts: aoVerts, ms: ms);
}

/// Decoded corner & attribute data for one 12-byte terrain quad record.
final class DecodedTerrainQuad {
  /// Creates a decoded terrain quad with vertex attributes, lighting, and
  /// triangle winding indices.
  const DecodedTerrainQuad({
    required this.positions,
    required this.normal,
    required this.colors,
    required this.skyLight,
    required this.blockLight,
    required this.quadFlip,
    required this.noVoxelTint,
    required this.indices,
  });

  /// Four `(x, y, z)` vertices (length 12).
  final Float32List positions;

  /// Unit face normal `(nx, ny, nz)` (length 3).
  final Float32List normal;

  /// Four linear `(r, g, b, a)` corner colors (length 16).
  final Float32List colors;

  /// Sky light `0..15` (`ls = skyLight / 15.0`).
  final int skyLight;

  /// Block light `0..15` (`lb = blockLight / 15.0`).
  final int blockLight;

  /// True when diagonal `1-3` is used (`ao0 + ao2 < ao1 + ao3`).
  final bool quadFlip;

  /// True when `terrain.frag` should skip per-cell `VoxelTint()`.
  final bool noVoxelTint;

  /// Six triangle indices in clockwise winding.
  final Int32List indices;
}

/// Bit-exact encoder, region-shifter, and CPU reference decoder for the
/// 96-bit (`3 × uint32`) terrain instanced quad format.
abstract final class TerrainQuadRecord {
  /// Number of `uint32` words per packed quad record.
  static const int wordCount = 3;

  /// Byte stride per packed quad record (`wordCount * 4`).
  static const int byteStride = 12;

  /// Word 0 bit flag selecting Mode 1 (sub-box face or diagonal plant blade).
  static const int flagSubQuad = 1 << 31;

  /// Word 1 bit flag marking a lowered liquid top or shaded plant root.
  static const int w1FlagLoweredOrRootShade = 1 << 19;

  /// Word 1 bit flag disabling directional face shading.
  static const int w1FlagNoFaceTint = 1 << 20;

  /// Word 1 bit flag disabling per-cell voxel tint in the fragment shader.
  static const int w1FlagNoVoxelTint = 1 << 21;

  /// Word 1 bit flag indicating the reverse-facing side of a diagonal plant blade.
  static const int w1FlagBackBlade = 1 << 25;

  static const List<int> _uAxis = [0, 0, 2, 2, 0, 0];
  static const List<int> _vAxis = [2, 2, 1, 1, 1, 1];
  static const List<int> _nAxis = [1, 1, 0, 0, 2, 2];

  static const List<int> _faceVerts = [
    0, 1, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, // +Y
    0, 0, 0, 0, 0, 1, 1, 0, 1, 1, 0, 0, // -Y
    1, 0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, // +X
    0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, // -X
    0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, 1, // +Z
    0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, // -Z
  ];
  static const List<int> _faceOffsets = [0, 1, 0, 0, -1, 0, 1, 0, 0, -1, 0, 0, 0, 0, 1, 0, 0, -1];

  /// Directional shading multipliers indexed by face `0..5`.
  static const List<double> faceTint = [1.0, 0.55, 0.82, 0.82, 0.70, 0.70];

  /// Ambient occlusion brightness factors indexed by AO level `0..3`.
  static const List<double> aoFactor = [0.50, 0.68, 0.84, 1.0];

  /// Packs a Mode 0 greedy cube or liquid quad (`w0, w1, w2`).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static ({int w0, int w1, int w2}) packGreedy({
    required int x,
    required int y,
    required int z,
    required int du,
    required int dv,
    required int face,
    required int skyLight,
    required int blockLight,
    required int ao0,
    required int ao1,
    required int ao2,
    required int ao3,
    required double r,
    required double g,
    required double b,
    double a = 1.0,
    bool lowered = false,
    bool noFaceTint = false,
    bool noVoxelTint = false,
  }) {
    assert(x >= 0 && x < 64 && z >= 0 && z < 64 && y >= 0 && y < 256);
    assert(du >= 1 && du <= 32 && dv >= 1 && dv <= 64);
    assert(face >= 0 && face < 6);
    final w0 = (x & 63) | ((z & 63) << 6) | ((y & 255) << 12) | (((du - 1) & 31) << 20) | (((dv - 1) & 63) << 25);
    final w1 = packWord1(
      face: face,
      skyLight: skyLight,
      blockLight: blockLight,
      ao0: ao0,
      ao1: ao1,
      ao2: ao2,
      ao3: ao3,
      loweredOrRootShade: lowered,
      noFaceTint: noFaceTint,
      noVoxelTint: noVoxelTint,
    );
    final w2 = packColor(r, g, b, a);
    return (w0: w0, w1: w1, w2: w2);
  }

  /// Packs a Mode 1 axis-aligned `1/16` sub-box face (`face <= 5`).
  ///
  /// [u0], [v0] are in `0..15`; [du], [dv] in `1..16`; [w16] is the face
  /// coordinate along the normal axis in `-1..30` (`0` = block min edge,
  /// `16` = block max edge).
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static ({int w0, int w1, int w2}) packSubBoxFace({
    required int x,
    required int y,
    required int z,
    required int u0,
    required int v0,
    required int du,
    required int dv,
    required int w16,
    required int face,
    required int skyLight,
    required int blockLight,
    required int ao0,
    required int ao1,
    required int ao2,
    required int ao3,
    required double r,
    required double g,
    required double b,
    double a = 1.0,
    bool noFaceTint = false,
    bool noVoxelTint = false,
  }) {
    assert(x >= 0 && x < 64 && z >= 0 && z < 64 && y >= 0 && y < 256);
    assert(face >= 0 && face <= 5);
    assert(u0 >= 0 && u0 <= 15 && v0 >= 0 && v0 <= 15);
    assert(du >= 1 && du <= 16 && dv >= 1 && dv <= 16);
    final duMinus1 = du - 1;
    final wBiased = (w16 + 1).clamp(0, 31);
    final w0 =
        (x & 63) |
        ((z & 63) << 6) |
        ((y & 255) << 12) |
        ((u0 & 15) << 20) |
        ((v0 & 15) << 24) |
        ((duMinus1 & 7) << 28) |
        flagSubQuad;
    final w1 =
        packWord1(
          face: face,
          skyLight: skyLight,
          blockLight: blockLight,
          ao0: ao0,
          ao1: ao1,
          ao2: ao2,
          ao3: ao3,
          noFaceTint: noFaceTint,
          noVoxelTint: noVoxelTint,
        ) |
        (((duMinus1 >> 3) & 1) << 22) |
        (((dv - 1) & 15) << 23) |
        ((wBiased & 31) << 27);
    final w2 = packColor(r, g, b, a);
    return (w0: w0, w1: w1, w2: w2);
  }

  /// Packs a Mode 1 diagonal plant blade (`face` `6` or `7`).
  static ({int w0, int w1, int w2}) packPlantBlade({
    required int x,
    required int y,
    required int z,
    required int face,
    required int halfWidthCentis,
    required int heightCentis,
    required int jxIndex,
    required int jzIndex,
    required int skyLight,
    required int blockLight,
    required double r,
    required double g,
    required double b,
    double a = 1.0,
    bool rootShade = false,
    bool backBlade = false,
  }) {
    assert(x >= 0 && x < 64 && z >= 0 && z < 64 && y >= 0 && y < 256);
    assert(face == 6 || face == 7);
    assert(halfWidthCentis >= 0 && halfWidthCentis <= 31);
    assert(heightCentis >= 16 && heightCentis <= 79);
    assert(jxIndex >= 0 && jxIndex <= 4 && jzIndex >= 0 && jzIndex <= 4);
    final w0 =
        (x & 63) |
        ((z & 63) << 6) |
        ((y & 255) << 12) |
        ((halfWidthCentis & 31) << 20) |
        (((heightCentis - 16) & 63) << 25) |
        flagSubQuad;
    final w1 =
        packWord1(
          face: face,
          skyLight: skyLight,
          blockLight: blockLight,
          ao0: 3,
          ao1: 3,
          ao2: 3,
          ao3: 3,
          loweredOrRootShade: rootShade,
          noFaceTint: true,
        ) |
        ((jzIndex & 7) << 22) |
        (backBlade ? w1FlagBackBlade : 0) |
        ((jxIndex & 7) << 27);
    final w2 = packColor(r, g, b, a);
    return (w0: w0, w1: w1, w2: w2);
  }

  /// Packs face direction, sky and block light, four corner AO levels, and
  /// shading flags into word 1 of a terrain quad record.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int packWord1({
    required int face,
    required int skyLight,
    required int blockLight,
    required int ao0,
    required int ao1,
    required int ao2,
    required int ao3,
    bool loweredOrRootShade = false,
    bool noFaceTint = false,
    bool noVoxelTint = false,
  }) =>
      (face & 7) |
      ((skyLight & 15) << 3) |
      ((blockLight & 15) << 7) |
      ((ao0 & 3) << 11) |
      ((ao1 & 3) << 13) |
      ((ao2 & 3) << 15) |
      ((ao3 & 3) << 17) |
      (loweredOrRootShade ? w1FlagLoweredOrRootShade : 0) |
      (noFaceTint ? w1FlagNoFaceTint : 0) |
      (noVoxelTint ? w1FlagNoVoxelTint : 0);

  /// Encodes linear RGBA into sqrt-gamma RGB (preserving dark AO precision) +
  /// linear alpha byte in `[24..31]`.
  static int packColor(double r, double g, double b, [double a = 1.0]) =>
      _sqrtUnorm8(r) | (_sqrtUnorm8(g) << 8) | (_sqrtUnorm8(b) << 16) | (_unorm8(a) << 24);

  /// Shifts a chunk-local [w0] by `(chunkDx * 16, chunkDz * 16)` in a region.
  /// Relies on `x` (`0..5`) and `z` (`6..11`) staying non-overlapping within bounds.
  static int shiftChunkOffset(int w0, int chunkDx, int chunkDz) => w0 + ((chunkDx * 16) | ((chunkDz * 16) << 6));

  /// CPU reference decoder matching `terrain_instanced.vert` bit-for-bit.
  static DecodedTerrainQuad decode(int w0, int w1, int w2) {
    final x = w0 & 63;
    final z = (w0 >> 6) & 63;
    final y = (w0 >> 12) & 255;
    final isSubQuad = (w0 & flagSubQuad) != 0;

    final face = w1 & 7;
    final skyLight = (w1 >> 3) & 15;
    final blockLight = (w1 >> 7) & 15;
    final ao0 = (w1 >> 11) & 3;
    final ao1 = (w1 >> 13) & 3;
    final ao2 = (w1 >> 15) & 3;
    final ao3 = (w1 >> 17) & 3;
    final aos = [ao0, ao1, ao2, ao3];
    final quadFlip = ao0 + ao2 < ao1 + ao3;
    final flag19 = (w1 & w1FlagLoweredOrRootShade) != 0;
    final noFaceTint = (w1 & w1FlagNoFaceTint) != 0;
    final noVoxelTint = (w1 & w1FlagNoVoxelTint) != 0;

    final rSqrt = (w2 & 0xFF) / 255.0;
    final gSqrt = ((w2 >> 8) & 0xFF) / 255.0;
    final bSqrt = ((w2 >> 16) & 0xFF) / 255.0;
    final br = rSqrt * rSqrt;
    final bg = gSqrt * gSqrt;
    final bb = bSqrt * bSqrt;
    final ba = ((w2 >> 24) & 0xFF) / 255.0;

    final positions = Float32List(12);
    final normal = Float32List(3);
    final colors = Float32List(16);

    if (!isSubQuad || face <= 5) {
      final f = face;
      final n = _nAxis[f];
      final u = _uAxis[f];
      final v = _vAxis[f];
      final k = f * 12;
      normal[0] = _faceOffsets[f * 3].toDouble();
      normal[1] = _faceOffsets[f * 3 + 1].toDouble();
      normal[2] = _faceOffsets[f * 3 + 2].toDouble();
      final fTint = noFaceTint ? 1.0 : faceTint[f];

      if (!isSubQuad) {
        final du = ((w0 >> 20) & 31) + 1;
        final dv = ((w0 >> 25) & 63) + 1;
        final top = flag19 ? VoxelShapeSpecs.liquidTopHeight : 1.0;
        final size = [1.0, 1.0, 1.0];
        size[u] = du.toDouble();
        size[v] = dv.toDouble();
        size[1] = (f >= 2 ? dv : 1) - 1 + top;
        for (var i = 0; i < 4; i++) {
          positions[i * 3] = x + _faceVerts[k + i * 3] * size[0];
          positions[i * 3 + 1] = y + _faceVerts[k + i * 3 + 1] * size[1];
          positions[i * 3 + 2] = z + _faceVerts[k + i * 3 + 2] * size[2];
          final t = fTint * aoFactor[aos[i]];
          colors[i * 4] = br * t;
          colors[i * 4 + 1] = bg * t;
          colors[i * 4 + 2] = bb * t;
          colors[i * 4 + 3] = ba;
        }
      } else {
        final u0 = (w0 >> 20) & 15;
        final v0 = (w0 >> 24) & 15;
        final du = ((((w1 >> 22) & 1) << 3) | ((w0 >> 28) & 7)) + 1;
        final dv = ((w1 >> 23) & 15) + 1;
        final w16 = ((w1 >> 27) & 31) - 1;
        final base = [x.toDouble(), y.toDouble(), z.toDouble()];
        final nCoord = base[n] + w16 / 16.0;
        for (var i = 0; i < 4; i++) {
          final cu = _faceVerts[k + i * 3 + u];
          final cv = _faceVerts[k + i * 3 + v];
          positions[i * 3 + u] = base[u] + (u0 + cu * du) / 16.0;
          positions[i * 3 + v] = base[v] + (v0 + cv * dv) / 16.0;
          positions[i * 3 + n] = nCoord;
          final t = fTint * aoFactor[aos[i]];
          colors[i * 4] = br * t;
          colors[i * 4 + 1] = bg * t;
          colors[i * 4 + 2] = bb * t;
          colors[i * 4 + 3] = ba;
        }
      }
    } else {
      // Diagonal plant blade (face 6 or 7).
      final halfW = ((w0 >> 20) & 31) / 100.0;
      final height = (((w0 >> 25) & 63) + 16) / 100.0;
      final jz = (((w1 >> 22) & 7) - 2) * 0.06;
      final backBlade = (w1 & w1FlagBackBlade) != 0;
      final jx = (((w1 >> 27) & 7) - 2) * 0.06;

      final cx = x + 0.5 + jx;
      final cz = z + 0.5 + jz;
      final dx = halfW;
      final dz = face == 6 ? halfW : -halfW;
      final sign = backBlade ? -1.0 : 1.0;
      const invSqrt2 = 0.7071067811865475;
      normal[0] = invSqrt2 * sign;
      normal[1] = 0.0;
      normal[2] = (face == 6 ? -invSqrt2 : invSqrt2) * sign;

      final ax = cx - dx * sign;
      final az = cz - dz * sign;
      final bx = cx + dx * sign;
      final bz = cz + dz * sign;
      final coords = [ax, y.toDouble(), az, ax, y + height, az, bx, y + height, bz, bx, y.toDouble(), bz];
      positions.setAll(0, coords);
      for (var i = 0; i < 4; i++) {
        final isBottom = i == 0 || i == 3;
        final shade = (flag19 && isBottom) ? 0.70 : 1.0;
        colors[i * 4] = br * shade;
        colors[i * 4 + 1] = bg * shade;
        colors[i * 4 + 2] = bb * shade;
        colors[i * 4 + 3] = ba;
      }
    }

    final indices = quadFlip ? Int32List.fromList([1, 2, 3, 1, 3, 0]) : Int32List.fromList([0, 1, 2, 0, 2, 3]);
    return DecodedTerrainQuad(
      positions: positions,
      normal: normal,
      colors: colors,
      skyLight: skyLight,
      blockLight: blockLight,
      quadFlip: quadFlip,
      noVoxelTint: noVoxelTint,
      indices: indices,
    );
  }

  /// Decodes an entire packed [Uint32List] quad stream into a [MeshSurface].
  static MeshSurface decodeSurface(Uint32List quads) {
    final count = quads.length ~/ wordCount;
    if (count == 0) {
      return MeshSurface(Float32List(0), Float32List(0), Float32List(0), Float32List(0), Int32List(0));
    }
    final positions = Float32List(count * 12);
    final normals = Float32List(count * 12);
    final colors = Float32List(count * 16);
    final light = Float32List(count * 8);
    final indices = Int32List(count * 6);
    for (var q = 0; q < count; q++) {
      final base = q * 3;
      final d = decode(quads[base], quads[base + 1], quads[base + 2]);
      final vBase = q * 4;
      positions.setAll(vBase * 3, d.positions);
      colors.setAll(vBase * 4, d.colors);
      final ls = d.skyLight / 15.0;
      final lb = d.blockLight / 15.0;
      for (var i = 0; i < 4; i++) {
        final vo = vBase + i;
        normals[vo * 3] = d.normal[0];
        normals[vo * 3 + 1] = d.normal[1];
        normals[vo * 3 + 2] = d.normal[2];
        light[vo * 2] = ls;
        light[vo * 2 + 1] = lb;
      }
      final iBase = q * 6;
      for (var i = 0; i < 6; i++) {
        indices[iBase + i] = vBase + d.indices[i];
      }
    }
    return MeshSurface(positions, normals, colors, light, indices);
  }

  static int _sqrtUnorm8(double linear) => (math.sqrt(linear.clamp(0.0, 1.0)) * 255.0).round();
  static int _unorm8(double v) => (v.clamp(0.0, 1.0) * 255.0).round();
}

/// Helper alias preserving [ChunkSize] dependency without unused import lint.
const int terrainChunkHeight = ChunkSize.sizeY;
