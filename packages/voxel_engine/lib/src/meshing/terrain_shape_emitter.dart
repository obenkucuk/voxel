import 'dart:typed_data';

import '../core/chunk_size.dart';
import '../core/voxel_render_shape.dart';
import 'terrain_greedy_pass.dart';
import 'terrain_mesher_scratch.dart';
import 'terrain_quad_record.dart';

/// Shape code for a standard full cube block.
const int terrainShapeCube = 0;

/// Shape code for a crossed-quad plant (such as tall grass).
const int terrainShapeCross = 1;

/// Shape code for a standing floor torch.
const int terrainShapeTorch = 3;

/// Shape code for a flower with a diagonal stem and top blossom box.
const int terrainShapeFlower = 4;

/// Shape code for a thin panel aligned along the Z face.
const int terrainShapePanelZ = 5;

/// Shape code for a thin panel aligned along the X face.
const int terrainShapePanelX = 6;

/// Shape code for a wall-mounted torch attached to an adjacent opaque face.
const int terrainShapeWallTorch = 7;

/// Shape code for a half-height bottom slab.
const int terrainShapeSlab = 8;

/// Shape code for a fence post that connects to adjacent opaque blocks or fences.
const int terrainShapeFence = 9;

/// Shape code for stairs ascending toward the north (`-Z`).
const int terrainShapeStairsN = 10;

/// Shape code for stairs ascending toward the east (`+X`).
const int terrainShapeStairsE = 11;

/// Shape code for stairs ascending toward the south (`+Z`).
const int terrainShapeStairsS = 12;

/// Shape code for stairs ascending toward the west (`-X`).
const int terrainShapeStairsW = 13;

/// Shape code for a low floor wire or dust layer.
const int terrainShapeWire = 14;

/// Shape code for a straight north-south rail segment.
const int terrainShapeRailNs = 15;

/// Shape code for a straight east-west rail segment.
const int terrainShapeRailEw = 16;

/// Shape code for a curved north-east rail segment.
const int terrainShapeRailNe = 17;

/// Shape code for a curved north-west rail segment.
const int terrainShapeRailNw = 18;

/// Shape code for a curved south-east rail segment.
const int terrainShapeRailSe = 19;

/// Shape code for a curved south-west rail segment.
const int terrainShapeRailSw = 20;

/// Shape code for a sloped rail ascending toward the north (`-Z`).
const int terrainShapeRailSlopeN = 21;

/// Shape code for a sloped rail ascending toward the east (`+X`).
const int terrainShapeRailSlopeE = 22;

/// Shape code for a sloped rail ascending toward the south (`+Z`).
const int terrainShapeRailSlopeS = 23;

/// Shape code for a sloped rail ascending toward the west (`-X`).
const int terrainShapeRailSlopeW = 24;

/// Shape code for a wall-mounted ladder.
const int terrainShapeLadder = 25;

/// Shape code for a block rendered from custom [VoxelRenderShape] sub-boxes.
const int terrainShapeCustom = 26;

/// All built-in non-custom shape codes for verification tests.
const List<int> terrainShapeIndices = [
  terrainShapeCube,
  terrainShapeCross,
  terrainShapeLiquid,
  terrainShapeTorch,
  terrainShapeFlower,
  terrainShapePanelZ,
  terrainShapePanelX,
  terrainShapeWallTorch,
  terrainShapeSlab,
  terrainShapeFence,
  terrainShapeStairsN,
  terrainShapeStairsE,
  terrainShapeStairsS,
  terrainShapeStairsW,
  terrainShapeWire,
  terrainShapeRailNs,
  terrainShapeRailEw,
  terrainShapeRailNe,
  terrainShapeRailNw,
  terrainShapeRailSe,
  terrainShapeRailSw,
  terrainShapeRailSlopeN,
  terrainShapeRailSlopeE,
  terrainShapeRailSlopeS,
  terrainShapeRailSlopeW,
  terrainShapeLadder,
];

/// Emits packed 12-byte quads for non-cube terrain shapes (plants, torches,
/// ladders, panels, slabs, fences, stairs, rails, wires, and custom `SubBox16`
/// lists) while sharing the mesher's isolate-local scratch volumes.
final class TerrainShapeEmitter {
  /// Creates a non-cube shape emitter backed by [scratch], block lookup tables,
  /// optional custom [renderShapes], and shared [stats].
  TerrainShapeEmitter({
    required TerrainMesherScratch scratch,
    required this.opaque256,
    required this.shape,
    required this.renderShapes,
    required this.stats,
  }) : _blocks = scratch.blocks,
       _sky = scratch.sky,
       _glow = scratch.glow;

  static const int _sizeY = ChunkSize.sizeY;
  static const int _air = 0;
  static final int _panel16 = (VoxelShapeSpecs.panelThickness * 16).round();
  static final int _slab16 = (VoxelShapeSpecs.slabHeight * 16).round();
  static final int _wire16 = (VoxelShapeSpecs.wireHeight * 16).round();
  static final int _fencePostMin16 = (VoxelShapeSpecs.fencePostMin * 16).round();
  static final int _fencePostMax16 = (VoxelShapeSpecs.fencePostMax * 16).round();
  static final int _ladderRailMin16 = (VoxelShapeSpecs.ladderRailMin * 16).round();
  static final int _ladderRailMax16 = (VoxelShapeSpecs.ladderRailMax * 16).round();
  static final int _torchMin16 = (VoxelShapeSpecs.torchMin * 16).round();
  static final int _torchMax16 = (VoxelShapeSpecs.torchMax * 16).round();
  static final int _torchHeight16 = (VoxelShapeSpecs.torchHeight * 16).round();
  static final int _wallTorchMinY16 = (VoxelShapeSpecs.wallTorchMinY * 16).round();
  static final int _wallTorchMaxY16 = (VoxelShapeSpecs.wallTorchMaxY * 16).round();
  static final int _wallTorchDepth16 = (VoxelShapeSpecs.wallTorchDepth * 16).round();
  static final int _crossHalfWidthCentis = (VoxelShapeSpecs.crossHalfWidth * 100).round();

  final Uint8List _blocks;
  final Uint8List _sky;
  final Uint8List _glow;

  /// 256-entry unboxed opacity lookup table (`1` = opaque, `0` = transparent)
  /// indexed by block ID.
  final Uint8List opaque256;

  /// Block shape code table indexed by block ID.
  final Uint8List shape;

  /// Optional custom render shapes indexed by block ID.
  final List<VoxelRenderShape>? renderShapes;

  /// Shared per-chunk statistics accumulator updated as quads are emitted.
  final TerrainMeshStats stats;

  int _lsi = terrainMaxLight;
  int _lbi = 0;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int _at(int x, int y, int z) {
    if (y < 0 || y >= _sizeY || terrainOutside(x, z)) return _air;
    return _blocks[terrainCellIndex(x, y, z)];
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool _opaqueAt(int x, int y, int z) {
    if (y < 0) return true;
    if (y >= _sizeY || terrainOutside(x, z)) return false;
    return opaque256[_blocks[terrainCellIndex(x, y, z)]] != 0;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void _lightUv(int x, int y, int z) {
    if (y >= _sizeY) {
      _lsi = terrainMaxLight;
      _lbi = 0;
    } else if (y < 0) {
      _lsi = 0;
      _lbi = 0;
    } else {
      final c = terrainCellIndex(x, y, z);
      _lsi = _sky[c];
      _lbi = _glow[c];
    }
  }

  /// Emits quads if [sh] is a non-cube shape and returns `true`.
  /// Returns `false` for full cubes and liquids handled by the greedy pass.
  bool emitNonCube({
    required int sh,
    required int id,
    required int x,
    required int y,
    required int z,
    required double br,
    required double bg,
    required double bb,
    required double ba,
    required List<int> aos,
    required TerrainQuadBuffer solid,
    required TerrainQuadBuffer cutout,
  }) {
    if (sh == terrainShapeCross || sh == terrainShapeFlower) {
      _emitPlantOrFlower(cutout, sh, x, y, z, br, bg, bb);
      return true;
    }
    if (sh == terrainShapeTorch) {
      _lightUv(x, y, z);
      _emitFlatSubBox(
        solid,
        x,
        y,
        z,
        _torchMin16,
        0,
        _torchMin16,
        _torchMax16,
        _torchHeight16,
        _torchMax16,
        br,
        bg,
        bb,
        0.45,
        0.32,
        0.18,
        0,
        15,
        _lsi,
        _lbi,
        tint: false,
      );
      return true;
    }
    if (sh == terrainShapeLadder) {
      _emitLadder(solid, x, y, z, br, bg, bb);
      return true;
    }
    if (sh == terrainShapePanelZ || sh == terrainShapePanelX || sh == terrainShapeWallTorch) {
      _emitWallOrPanel(solid, sh, x, y, z, br, bg, bb);
      return true;
    }

    final isRail = sh >= terrainShapeRailNs && sh <= terrainShapeRailSlopeW;
    if ((sh >= terrainShapeSlab && sh <= terrainShapeStairsW) || sh == terrainShapeWire || isRail) {
      final cullSame = sh == terrainShapeSlab || sh == terrainShapeFence || isRail;
      if (isRail) {
        _emitRail(solid, x, y, z, id, sh, aos, br, bg, bb);
      } else if (sh == terrainShapeSlab) {
        _emitSubBox16(solid, x, y, z, id, cullSame, aos, 0, 0, 0, 16, _slab16, 16, br, bg, bb);
      } else if (sh == terrainShapeWire) {
        _emitSubBox16(solid, x, y, z, id, cullSame, aos, 0, 0, 0, 16, _wire16, 16, br, bg, bb);
      } else if (sh == terrainShapeFence) {
        _emitFence(solid, x, y, z, id, aos, br, bg, bb);
      } else {
        _emitStairs(solid, x, y, z, id, sh, cullSame, aos, br, bg, bb);
      }
      return true;
    }

    if (sh == terrainShapeCustom) {
      final custom = renderShapes != null && id < renderShapes!.length ? renderShapes![id] : null;
      if (custom != null && custom.subBoxes.isNotEmpty) {
        _emitCustomSubBoxes(solid, x, y, z, id, custom.subBoxes, aos, br, bg, bb, ba);
        return true;
      }
    }
    return false;
  }

  void _emitPlantOrFlower(TerrainQuadBuffer cutout, int sh, int x, int y, int z, double br, double bg, double bb) {
    _lightUv(x, y, z);
    final ls = _lsi;
    final lb = _lbi;
    final jxIndex = (x * 7 + z * 13 + y) % 5;
    final jzIndex = (x * 3 + z * 11) % 5;
    if (sh == terrainShapeCross) {
      final heightCentis = 55 + ((x + z) % 3) * 10;
      stats.recordYBounds(y.toDouble(), y + heightCentis / 100.0);
      for (var k = 0; k < 2; k++) {
        final fBlade = 6 + k;
        final front = TerrainQuadRecord.packPlantBlade(
          x: x,
          y: y,
          z: z,
          face: fBlade,
          halfWidthCentis: _crossHalfWidthCentis,
          heightCentis: heightCentis,
          jxIndex: jxIndex,
          jzIndex: jzIndex,
          skyLight: ls,
          blockLight: lb,
          r: br,
          g: bg,
          b: bb,
          rootShade: true,
        );
        cutout.addQuad(front.w0, front.w1, front.w2);
        final back = TerrainQuadRecord.packPlantBlade(
          x: x,
          y: y,
          z: z,
          face: fBlade,
          halfWidthCentis: _crossHalfWidthCentis,
          heightCentis: heightCentis,
          jxIndex: jxIndex,
          jzIndex: jzIndex,
          skyLight: ls,
          blockLight: lb,
          r: br,
          g: bg,
          b: bb,
          rootShade: true,
          backBlade: true,
        );
        cutout.addQuad(back.w0, back.w1, back.w2);
      }
      return;
    }

    const sr = 0.30;
    const sg = 0.55;
    const sb = 0.22;
    final stemFront = TerrainQuadRecord.packPlantBlade(
      x: x,
      y: y,
      z: z,
      face: 6,
      halfWidthCentis: 5,
      heightCentis: 45,
      jxIndex: jxIndex,
      jzIndex: jzIndex,
      skyLight: ls,
      blockLight: lb,
      r: sr,
      g: sg,
      b: sb,
    );
    cutout.addQuad(stemFront.w0, stemFront.w1, stemFront.w2);
    final stemBack = TerrainQuadRecord.packPlantBlade(
      x: x,
      y: y,
      z: z,
      face: 6,
      halfWidthCentis: 5,
      heightCentis: 45,
      jxIndex: jxIndex,
      jzIndex: jzIndex,
      skyLight: ls,
      blockLight: lb,
      r: sr,
      g: sg,
      b: sb,
      backBlade: true,
    );
    cutout.addQuad(stemBack.w0, stemBack.w1, stemBack.w2);

    final c0x = (8 + (jxIndex - 2)).clamp(2, 14);
    final c0z = (8 + (jzIndex - 2)).clamp(2, 14);
    _emitFlatSubBox(cutout, x, y, z, c0x - 2, 6, c0z - 2, c0x + 2, 10, c0z + 2, br, bg, bb, br, bg, bb, ls, lb, ls, lb);
  }

  void _emitWallOrPanel(TerrainQuadBuffer solid, int sh, int x, int y, int z, double br, double bg, double bb) {
    _lightUv(x, y, z);
    final ls = _lsi;
    final lb = _lbi;
    if (sh == terrainShapeWallTorch) {
      int lx, ly, lz, hx, hy, hz;
      if (_opaqueAt(x - 1, y, z)) {
        lx = 0;
        ly = _wallTorchMinY16;
        lz = _torchMin16;
        hx = _wallTorchDepth16;
        hy = _wallTorchMaxY16;
        hz = _torchMax16;
      } else if (_opaqueAt(x + 1, y, z)) {
        lx = 16 - _wallTorchDepth16;
        ly = _wallTorchMinY16;
        lz = _torchMin16;
        hx = 16;
        hy = _wallTorchMaxY16;
        hz = _torchMax16;
      } else if (_opaqueAt(x, y, z - 1)) {
        lx = _torchMin16;
        ly = _wallTorchMinY16;
        lz = 0;
        hx = _torchMax16;
        hy = _wallTorchMaxY16;
        hz = _wallTorchDepth16;
      } else {
        lx = _torchMin16;
        ly = _wallTorchMinY16;
        lz = 16 - _wallTorchDepth16;
        hx = _torchMax16;
        hy = _wallTorchMaxY16;
        hz = 16;
      }
      _emitFlatSubBox(solid, x, y, z, lx, ly, lz, hx, hy, hz, br, bg, bb, 0.45, 0.32, 0.18, 0, 15, 0, 15);
      return;
    }

    final t = _panel16;
    const kr = 0.85;
    const kg = 0.75;
    const kb = 0.35;
    if (sh == terrainShapePanelZ) {
      _emitFlatSubBox(solid, x, y, z, 0, 0, 0, 16, 16, t, br, bg, bb, br, bg, bb, ls, lb, ls, lb);
      _emitFlatSubBox(solid, x, y, z, 12, 7, -1, 15, 9, t + 1, kr, kg, kb, kr, kg, kb, ls, lb, ls, lb);
    } else {
      _emitFlatSubBox(solid, x, y, z, 0, 0, 0, t, 16, 16, br, bg, bb, br, bg, bb, ls, lb, ls, lb);
      _emitFlatSubBox(solid, x, y, z, -1, 7, 12, t + 1, 9, 15, kr, kg, kb, kr, kg, kb, ls, lb, ls, lb);
    }
  }

  void _emitStairs(
    TerrainQuadBuffer solid,
    int x,
    int y,
    int z,
    int id,
    int sh,
    bool cullSame,
    List<int> aos,
    double br,
    double bg,
    double bb,
  ) {
    _emitSubBox16(solid, x, y, z, id, cullSame, aos, 0, 0, 0, 16, _slab16, 16, br, bg, bb);
    int slx, sly, slz, shx, shy, shz;
    if (sh == terrainShapeStairsN) {
      slx = 0;
      sly = _slab16;
      slz = 0;
      shx = 16;
      shy = 16;
      shz = _slab16;
    } else if (sh == terrainShapeStairsS) {
      slx = 0;
      sly = _slab16;
      slz = _slab16;
      shx = 16;
      shy = 16;
      shz = 16;
    } else if (sh == terrainShapeStairsE) {
      slx = _slab16;
      sly = _slab16;
      slz = 0;
      shx = 16;
      shy = 16;
      shz = 16;
    } else {
      slx = 0;
      sly = _slab16;
      slz = 0;
      shx = _slab16;
      shy = 16;
      shz = 16;
    }
    _emitSubBox16(solid, x, y, z, id, cullSame, aos, slx, sly, slz, shx, shy, shz, br, bg, bb, skipMask: 1 << 1);
  }

  void _emitSubBox16(
    TerrainQuadBuffer s,
    int x,
    int y,
    int z,
    int id,
    bool cullSame,
    List<int> aos,
    int x0,
    int y0,
    int z0,
    int x1,
    int y1,
    int z1,
    double br,
    double bg,
    double bb, {
    double ba = 1.0,
    int skipMask = 0,
    bool noFaceTint = false,
    bool noVoxelTint = false,
    int? overrideSky,
    int? overrideBlock,
  }) {
    final uLo0 = x0, uLo1 = y0, uLo2 = z0;
    final uHi0 = x1, uHi1 = y1, uHi2 = z1;
    stats.recordYBounds(y + y0 / 16.0, y + y1 / 16.0);

    for (var f = 0; f < 6; f++) {
      if ((skipMask & (1 << f)) != 0) continue;
      final oxf = terrainFaceOffsets[f * 3];
      final oyf = terrainFaceOffsets[f * 3 + 1];
      final ozf = terrainFaceOffsets[f * 3 + 2];
      final positive = (oxf + oyf + ozf) > 0;
      final n = terrainNormalAxis[f];
      final u = terrainUAxis[f];
      final v = terrainVAxis[f];
      final w16 = positive ? terrainAxis3(n, uHi0, uHi1, uHi2) : terrainAxis3(n, uLo0, uLo1, uLo2);
      final flush = w16 == (positive ? 16 : 0);

      var ax = x;
      var ay = y;
      var az = z;
      if (flush) {
        ax += oxf;
        ay += oyf;
        az += ozf;
        if (ay < 0) continue;
        final nb = _at(ax, ay, az);
        if (nb != _air) {
          if (opaque256[nb] != 0) continue;
          if (cullSame && nb == id) continue;
        }
      }

      if (overrideSky != null && overrideBlock != null) {
        _lsi = overrideSky;
        _lbi = overrideBlock;
      } else {
        _lightUv(ax, ay, az);
      }

      if (flush) {
        final k = f * 12;
        for (var i = 0; i < 4; i++) {
          final sx = terrainFaceVerts[k + i * 3] == 0 ? -1 : 1;
          final sy = terrainFaceVerts[k + i * 3 + 1] == 0 ? -1 : 1;
          final sz = terrainFaceVerts[k + i * 3 + 2] == 0 ? -1 : 1;
          int s1, s2, cr;
          if (oyf != 0) {
            s1 = _opaqueAt(ax + sx, ay, az) ? 1 : 0;
            s2 = _opaqueAt(ax, ay, az + sz) ? 1 : 0;
            cr = _opaqueAt(ax + sx, ay, az + sz) ? 1 : 0;
          } else if (oxf != 0) {
            s1 = _opaqueAt(ax, ay + sy, az) ? 1 : 0;
            s2 = _opaqueAt(ax, ay, az + sz) ? 1 : 0;
            cr = _opaqueAt(ax, ay + sy, az + sz) ? 1 : 0;
          } else {
            s1 = _opaqueAt(ax + sx, ay, az) ? 1 : 0;
            s2 = _opaqueAt(ax, ay + sy, az) ? 1 : 0;
            cr = _opaqueAt(ax + sx, ay + sy, az) ? 1 : 0;
          }
          aos[i] = terrainAo(s1, s2, cr);
          if (aos[i] < 3) stats.aoVerts++;
        }
      } else {
        aos[0] = aos[1] = aos[2] = aos[3] = 3;
      }

      final u0 = terrainAxis3(u, uLo0, uLo1, uLo2).clamp(0, 15);
      final v0 = terrainAxis3(v, uLo0, uLo1, uLo2).clamp(0, 15);
      final du = (terrainAxis3(u, uHi0, uHi1, uHi2) - u0).clamp(1, 16);
      final dv = (terrainAxis3(v, uHi0, uHi1, uHi2) - v0).clamp(1, 16);
      final packed = TerrainQuadRecord.packSubBoxFace(
        x: x,
        y: y,
        z: z,
        u0: u0,
        v0: v0,
        du: du,
        dv: dv,
        w16: w16,
        face: f,
        skyLight: _lsi,
        blockLight: _lbi,
        ao0: aos[0],
        ao1: aos[1],
        ao2: aos[2],
        ao3: aos[3],
        r: br,
        g: bg,
        b: bb,
        a: ba,
        noFaceTint: noFaceTint,
        noVoxelTint: noVoxelTint,
      );
      s.addQuad(packed.w0, packed.w1, packed.w2);
    }
  }

  void _emitFlatSubBox(
    TerrainQuadBuffer s,
    int x,
    int y,
    int z,
    int x0,
    int y0,
    int z0,
    int x1,
    int y1,
    int z1,
    double tr,
    double tg,
    double tb,
    double sr,
    double sg,
    double sb,
    int topSky,
    int topBlock,
    int sideSky,
    int sideBlock, {
    bool tint = true,
  }) {
    stats.recordYBounds(y + y0 / 16.0, y + y1 / 16.0);
    for (var f = 0; f < 6; f++) {
      final n = terrainNormalAxis[f];
      final u = terrainUAxis[f];
      final v = terrainVAxis[f];
      final positive = (terrainFaceOffsets[f * 3] + terrainFaceOffsets[f * 3 + 1] + terrainFaceOffsets[f * 3 + 2]) > 0;
      final w16 = positive ? terrainAxis3(n, x1, y1, z1) : terrainAxis3(n, x0, y0, z0);
      final u0 = terrainAxis3(u, x0, y0, z0).clamp(0, 15);
      final v0 = terrainAxis3(v, x0, y0, z0).clamp(0, 15);
      final du = (terrainAxis3(u, x1, y1, z1) - u0).clamp(1, 16);
      final dv = (terrainAxis3(v, x1, y1, z1) - v0).clamp(1, 16);
      final packed = TerrainQuadRecord.packSubBoxFace(
        x: x,
        y: y,
        z: z,
        u0: u0,
        v0: v0,
        du: du,
        dv: dv,
        w16: w16,
        face: f,
        skyLight: f == 0 ? topSky : sideSky,
        blockLight: f == 0 ? topBlock : sideBlock,
        ao0: 3,
        ao1: 3,
        ao2: 3,
        ao3: 3,
        r: f == 0 ? tr : sr,
        g: f == 0 ? tg : sg,
        b: f == 0 ? tb : sb,
        noFaceTint: !tint,
      );
      s.addQuad(packed.w0, packed.w1, packed.w2);
    }
  }

  void _emitLadder(TerrainQuadBuffer solid, int x, int y, int z, double br, double bg, double bb) {
    _lightUv(x, y, z);
    final ls = _lsi;
    final lb = _lbi;
    final int wall;
    if (_opaqueAt(x - 1, y, z)) {
      wall = 0;
    } else if (_opaqueAt(x + 1, y, z)) {
      wall = 1;
    } else if (_opaqueAt(x, y, z + 1)) {
      wall = 3;
    } else {
      wall = 2;
    }

    void bar(int u0, int v0, int y0, int u1, int v1, int y1, double r, double g, double b) {
      final int ax0, az0, ax1, az1;
      if (wall == 0) {
        ax0 = v0;
        ax1 = v1;
        az0 = u0;
        az1 = u1;
      } else if (wall == 1) {
        ax0 = 16 - v1;
        ax1 = 16 - v0;
        az0 = u0;
        az1 = u1;
      } else if (wall == 2) {
        ax0 = u0;
        ax1 = u1;
        az0 = v0;
        az1 = v1;
      } else {
        ax0 = u0;
        ax1 = u1;
        az0 = 16 - v1;
        az1 = 16 - v0;
      }
      _emitFlatSubBox(solid, x, y, z, ax0, y0, az0, ax1, y1, az1, r, g, b, r, g, b, ls, lb, ls, lb);
    }

    bar(_ladderRailMin16, 0, 0, _ladderRailMin16 + 2, 2, 16, br, bg, bb);
    bar(_ladderRailMax16 - 2, 0, 0, _ladderRailMax16, 2, 16, br, bg, bb);
    final rr = br * 0.78;
    final rg = bg * 0.78;
    final rb = bb * 0.78;
    for (var i = 0; i < 4; i++) {
      final ry = 2 + i * 4;
      bar(_ladderRailMin16, 1, ry, _ladderRailMax16, 3, ry + 2, rr, rg, rb);
    }
  }

  void _emitRail(
    TerrainQuadBuffer solid,
    int x,
    int y,
    int z,
    int id,
    int sh,
    List<int> aos,
    double br,
    double bg,
    double bb,
  ) {
    const cullSame = true;
    const tr = 0.42;
    const tg = 0.30;
    const tb = 0.17;

    void barsZ(int z0, int z1, int yo) {
      _emitSubBox16(solid, x, y, z, id, cullSame, aos, 3, yo + 1, z0, 5, yo + 2, z1, br, bg, bb);
      _emitSubBox16(solid, x, y, z, id, cullSame, aos, 11, yo + 1, z0, 13, yo + 2, z1, br, bg, bb);
    }

    void barsX(int x0, int x1, int yo) {
      _emitSubBox16(solid, x, y, z, id, cullSame, aos, x0, yo + 1, 3, x1, yo + 2, 5, br, bg, bb);
      _emitSubBox16(solid, x, y, z, id, cullSame, aos, x0, yo + 1, 11, x1, yo + 2, 13, br, bg, bb);
    }

    void tieZ(int zc, int yo) =>
        _emitSubBox16(solid, x, y, z, id, cullSame, aos, 1, yo, zc - 1, 15, yo + 1, zc + 2, tr, tg, tb);
    void tieX(int xc, int yo) =>
        _emitSubBox16(solid, x, y, z, id, cullSame, aos, xc - 1, yo, 1, xc + 2, yo + 1, 15, tr, tg, tb);

    if (sh == terrainShapeRailNs) {
      tieZ(3, 0);
      tieZ(12, 0);
      barsZ(0, 16, 0);
    } else if (sh == terrainShapeRailEw) {
      tieX(3, 0);
      tieX(12, 0);
      barsX(0, 16, 0);
    } else if (sh == terrainShapeRailNe) {
      tieZ(3, 0);
      tieX(12, 0);
      barsZ(0, 8, 0);
      barsX(8, 16, 0);
    } else if (sh == terrainShapeRailNw) {
      tieZ(3, 0);
      tieX(3, 0);
      barsZ(0, 8, 0);
      barsX(0, 8, 0);
    } else if (sh == terrainShapeRailSe) {
      tieZ(12, 0);
      tieX(12, 0);
      barsZ(8, 16, 0);
      barsX(8, 16, 0);
    } else if (sh == terrainShapeRailSw) {
      tieZ(12, 0);
      tieX(3, 0);
      barsZ(8, 16, 0);
      barsX(0, 8, 0);
    } else {
      for (var i = 0; i < 4; i++) {
        final lo = i * 4;
        final hi = lo + 4;
        final yo = i * 4;
        if (sh == terrainShapeRailSlopeE) {
          tieX(lo + 2, yo);
          barsX(lo, hi, yo);
        } else if (sh == terrainShapeRailSlopeW) {
          tieX(16 - lo - 2, yo);
          barsX(16 - hi, 16 - lo, yo);
        } else if (sh == terrainShapeRailSlopeS) {
          tieZ(lo + 2, yo);
          barsZ(lo, hi, yo);
        } else {
          tieZ(16 - lo - 2, yo);
          barsZ(16 - hi, 16 - lo, yo);
        }
      }
    }
  }

  void _emitFence(
    TerrainQuadBuffer solid,
    int x,
    int y,
    int z,
    int id,
    List<int> aos,
    double br,
    double bg,
    double bb,
  ) {
    const cullSame = true;
    final p0 = _fencePostMin16;
    final p1 = _fencePostMax16;
    const r0 = 7;
    const r1 = 9;
    _emitSubBox16(solid, x, y, z, id, cullSame, aos, p0, 0, p0, p1, 16, p1, br, bg, bb);

    bool joins(int dx, int dz) {
      final n = _at(x + dx, y, z + dz);
      return n != _air && (opaque256[n] != 0 || shape[n] == terrainShapeFence);
    }

    void rails(int lx, int lz, int hx, int hz) {
      _emitSubBox16(solid, x, y, z, id, cullSame, aos, lx, 6, lz, hx, 8, hz, br, bg, bb);
      _emitSubBox16(solid, x, y, z, id, cullSame, aos, lx, 12, lz, hx, 14, hz, br, bg, bb);
    }

    if (joins(1, 0)) rails(p1, r0, 16, r1);
    if (joins(-1, 0)) rails(0, r0, p0, r1);
    if (joins(0, 1)) rails(r0, p1, r1, 16);
    if (joins(0, -1)) rails(r0, 0, r1, p0);
  }

  void _emitCustomSubBoxes(
    TerrainQuadBuffer solid,
    int x,
    int y,
    int z,
    int id,
    List<SubBox16> boxes,
    List<int> aos,
    double br,
    double bg,
    double bb,
    double ba,
  ) {
    for (final b in boxes) {
      var r = br;
      var g = bg;
      var bl = bb;
      var a = ba;
      final ov = b.colorOverride;
      if (ov != null) {
        a = ((ov >>> 24) & 0xFF) / 255.0;
        r = srgbByteToLinear((ov >>> 16) & 0xFF);
        g = srgbByteToLinear((ov >>> 8) & 0xFF);
        bl = srgbByteToLinear(ov & 0xFF);
      }
      _emitSubBox16(solid, x, y, z, id, true, aos, b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ, r, g, bl, ba: a);
    }
  }
}
