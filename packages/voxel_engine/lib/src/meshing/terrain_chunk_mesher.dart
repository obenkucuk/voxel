import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/chunk_size.dart';
import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';
import 'terrain_greedy_pass.dart';
import 'terrain_light_solver.dart';
import 'terrain_mesher_scratch.dart';
import 'terrain_quad_record.dart';
import 'terrain_shape_emitter.dart';
import 'terrain_visibility_builder.dart';

/// Alias highlighting this mesher's 12-byte open-world terrain pipeline.
typedef TerrainChunkMesher = ChunkMesher;

/// Builds [TerrainChunkMesh] / [ChunkMeshResult] from a [VoxelBlockTable].
extension VoxelBlockTableMesher on VoxelBlockTable {
  /// Creates a [ChunkMesher] configured from this block table's palette,
  /// shapes, opacity, and emission arrays.
  ChunkMesher mesher({bool lighting = true}) => ChunkMesher(
    palette: palette,
    shape: shapes,
    opaque: opaque,
    emission: emission,
    lighting: lighting,
    renderShapes: [for (var i = 0; i < count; i++) renderShapeOf(i)],
  );
}

/// High-speed greedy mesher emitting 12-byte (`3 × uint32`) instanced quads,
/// shift-addressed surface-seeded sky/block light volumes, and 15-bit per-section
/// cave visibility sets (`Uint16List(8)`).
///
/// Work buffers (`64 × 64 × 128` light & block volume + sentinel walls) are
/// isolate-local singletons so zero large allocations happen per chunk.
final class ChunkMesher {
  /// Creates a terrain chunk mesher using the given block [palette], [shape],
  /// [opaque], and [emission] lookup tables.
  factory ChunkMesher({
    required Float32List palette,
    required Uint8List shape,
    required Uint8List opaque,
    required Uint8List emission,
    bool lighting = true,
    List<VoxelRenderShape>? renderShapes,
  }) {
    final opaque256 = Uint8List(256)..fillRange(0, 256, 1);
    final skippableOpaque256 = Uint8List(256);
    final blockFlags = Uint8List(256);
    for (var i = 0; i < opaque.length && i < 255; i++) {
      final isOpaque = opaque[i] != 0;
      opaque256[i] = isOpaque ? 1 : 0;
      final hasShape = i < shape.length;
      final sh = hasShape ? shape[i] : terrainShapeCube;
      final ba = i * 4 + 3 < palette.length ? palette[i * 4 + 3] : 1.0;
      final glows = i < emission.length && emission[i] >= glowThreshold;
      if (isOpaque && hasShape && sh == terrainShapeCube && !glows && ba >= 0.99) {
        skippableOpaque256[i] = 1;
      }
      if (i > 0 && hasShape) {
        final isLiquid = sh == terrainShapeLiquid;
        final isNonCube = sh != terrainShapeCube && !isLiquid;
        final toLiquid = isLiquid || ba < 0.99;
        final cubeGlows = !toLiquid && glows;
        var flags = 0;
        if (isNonCube) flags |= _flagNonCube | _flagNeedsPalette;
        if (isLiquid) flags |= _flagLiquidShape;
        if (toLiquid) flags |= _flagToLiquid;
        if (cubeGlows) flags |= _flagGlows | _flagNeedsPalette;
        blockFlags[i] = flags;
      }
    }
    final scratch = TerrainMesherScratch.shared();
    final stats = TerrainMeshStats();
    return ChunkMesher._(
      opaque256,
      skippableOpaque256,
      blockFlags,
      scratch,
      stats,
      TerrainLightSolver(opaque256: opaque256, shape: shape, emission: emission, lighting: lighting),
      TerrainShapeEmitter(
        scratch: scratch,
        opaque256: opaque256,
        shape: shape,
        renderShapes: renderShapes,
        stats: stats,
      ),
      palette: palette,
      shape: shape,
      emission: emission,
      lighting: lighting,
      renderShapes: renderShapes,
    );
  }

  ChunkMesher._(
    this._opaque256,
    this._skippableOpaque256,
    this._blockFlags,
    this._scratch,
    this._stats,
    this._lightSolver,
    this._shapeEmitter, {
    required this.palette,
    required this.shape,
    required this.emission,
    required this.lighting,
    required this.renderShapes,
  }) : _blocks = _scratch.blocks,
       _sky = _scratch.sky,
       _glow = _scratch.glow,
       _faces = _scratch.faces,
       _sliceActive = _scratch.sliceActive,
       _sectionFlags = _scratch.sectionFlags;

  /// Lowered top height of a surface liquid cell with no matching liquid above.
  static const double liquidTop = terrainLiquidTop;

  /// Strong emitter threshold routed to the unlit `glow` pass.
  static const int glowThreshold = 10;

  /// All built-in non-custom shape codes for verification tests.
  @visibleForTesting
  static const List<int> shapeIndices = terrainShapeIndices;

  /// Tests only: seeds the sky BFS from every lit cell instead of only side frontiers.
  @visibleForTesting
  static bool fullSkySeed = false;

  /// Tests only: disables `16³` empty/enclosed-opaque section skipping for equivalence checks.
  @visibleForTesting
  static bool skipSections = true;

  /// Tests only: number of `16³` sections skipped in the most recent [buildPacked] call.
  @visibleForTesting
  int lastSkippedSections = 0;

  /// No-neighbour helper for isolated chunk testing.
  static const List<Uint8List?> noNeighbours = [null, null, null, null, null, null, null, null];

  static const int _sizeX = ChunkSize.sizeX;
  static const int _sizeZ = ChunkSize.sizeZ;
  static const int _sizeY = ChunkSize.sizeY;
  static const int _chunkVolume = ChunkSize.volume;
  static const int _air = 0;
  static const int _maxLight = terrainMaxLight;
  static const int _flagNonCube = 1 << 0;
  static const int _flagLiquidShape = 1 << 1;
  static const int _flagToLiquid = 1 << 2;
  static const int _flagGlows = 1 << 3;
  static const int _flagNeedsPalette = 1 << 4;

  static const TerrainVisibilityBuilder _visibilityBuilder = TerrainVisibilityBuilder();

  /// Linear RGBA color palette indexed by `blockId * 4`.
  final Float32List palette;

  /// Block shape code table indexed by block ID.
  final Uint8List shape;
  final Uint8List _opaque256;
  final Uint8List _skippableOpaque256;
  final Uint8List _blockFlags;

  /// Block light emission levels (`0..15`) indexed by block ID.
  final Uint8List emission;

  /// Whether sky and block lighting calculations are enabled.
  final bool lighting;

  /// Optional custom render shapes indexed by block ID.
  final List<VoxelRenderShape>? renderShapes;

  final TerrainMesherScratch _scratch;
  final TerrainMeshStats _stats;
  final TerrainLightSolver _lightSolver;
  final TerrainShapeEmitter _shapeEmitter;

  final Uint8List _blocks;
  final Uint8List _sky;
  final Uint8List _glow;
  final List<Int32List> _faces;
  final Uint8List _sliceActive;
  final Uint8List _sectionFlags;

  final TerrainQuadBuffer _solidOut = TerrainQuadBuffer();
  final TerrainQuadBuffer _liquidOut = TerrainQuadBuffer();
  final TerrainQuadBuffer _cutoutOut = TerrainQuadBuffer();
  final TerrainQuadBuffer _glowOut = TerrainQuadBuffer();
  final List<int> _aos = List<int>.filled(4, 0);

  int _topY = _sizeY - 1;
  int _lsi = _maxLight;
  int _lbi = 0;

  /// Deterministic per-cell colour multiplier (`0.93..1.07`) matching
  /// `terrain.frag`'s `VoxelTint()`.
  static double voxelTint(int x, int y, int z) => terrainVoxelTint(x, y, z);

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
    return _opaque256[_blocks[terrainCellIndex(x, y, z)]] != 0;
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void _lightUv(int x, int y, int z) {
    if (y >= _sizeY) {
      _lsi = _maxLight;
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

  static int _findChunkTopY(Uint8List vol) {
    // 256 bytes per horizontal layer = 32 uint64 words.
    if ((vol.offsetInBytes & 7) == 0) {
      final words = Uint64List.view(vol.buffer, vol.offsetInBytes, _chunkVolume >> 3);
      for (var y = _sizeY - 1; y >= 0; y--) {
        final base = y << 5;
        for (var i = 0; i < 32; i++) {
          if (words[base + i] != 0) return y;
        }
      }
      return -1;
    }
    for (var y = _sizeY - 1; y >= 0; y--) {
      final base = y << 8;
      for (var i = 0; i < 256; i++) {
        if (vol[base + i] != 0) return y;
      }
    }
    return -1;
  }

  void _fillRing(List<Uint8List?> ring) {
    var topY = -1;
    void copyAt(Uint8List? vol, int ox, int oz) {
      final t = _copyChunk(vol, ox, oz);
      if (t > topY) topY = t;
    }

    copyAt(ring[0], 0, 0);
    copyAt(ring[1], -_sizeX, 0);
    copyAt(ring[2], _sizeX, 0);
    copyAt(ring[3], 0, -_sizeZ);
    copyAt(ring[4], 0, _sizeZ);
    copyAt(ring[5], -_sizeX, -_sizeZ);
    copyAt(ring[6], _sizeX, -_sizeZ);
    copyAt(ring[7], -_sizeX, _sizeZ);
    copyAt(ring[8], _sizeX, _sizeZ);
    _topY = topY;
  }

  int _copyChunk(Uint8List? vol, int ox, int oz) {
    final prevTopY = _scratch.prevTopY;
    if (vol == null || vol.length < _chunkVolume) {
      for (var y = 0; y <= prevTopY; y++) {
        for (var z = 0; z < _sizeZ; z++) {
          final dst = terrainCellIndex(ox, y, oz + z);
          _blocks.fillRange(dst, dst + _sizeX, 0);
        }
      }
      return -1;
    }
    final topY = _findChunkTopY(vol);
    for (var y = 0; y <= topY; y++) {
      for (var z = 0; z < _sizeZ; z++) {
        final dst = terrainCellIndex(ox, y, oz + z);
        _blocks.setRange(dst, dst + _sizeX, vol, ChunkSize.index(0, y, z));
      }
    }
    if (topY < prevTopY) {
      for (var y = topY + 1; y <= prevTopY; y++) {
        for (var z = 0; z < _sizeZ; z++) {
          final dst = terrainCellIndex(ox, y, oz + z);
          _blocks.fillRange(dst, dst + _sizeX, 0);
        }
      }
    }
    return topY;
  }

  bool _isSectionShellOpaque(int yBase) {
    final yTop = yBase + 16;
    if (yTop >= _sizeY) return false;
    final opaque = _opaque256;
    final blocks = _blocks;
    // Top cap (y = yBase + 16)
    for (var z = 0; z < _sizeZ; z++) {
      final row = terrainCellIndex(0, yTop, z);
      for (var x = 0; x < _sizeX; x++) {
        if (opaque[blocks[row + x]] == 0) return false;
      }
    }
    // Bottom cap (y = yBase - 1; yBase == 0 is already occluded by ay < 0)
    if (yBase > 0) {
      final yBot = yBase - 1;
      for (var z = 0; z < _sizeZ; z++) {
        final row = terrainCellIndex(0, yBot, z);
        for (var x = 0; x < _sizeX; x++) {
          if (opaque[blocks[row + x]] == 0) return false;
        }
      }
    }
    // Four vertical side shells (-X, +X, -Z, +Z)
    for (var y = yBase; y < yTop; y++) {
      for (var z = 0; z < _sizeZ; z++) {
        if (opaque[blocks[terrainCellIndex(-1, y, z)]] == 0 || opaque[blocks[terrainCellIndex(_sizeX, y, z)]] == 0) {
          return false;
        }
      }
      final rowNegZ = terrainCellIndex(0, y, -1);
      final rowPosZ = terrainCellIndex(0, y, _sizeZ);
      for (var x = 0; x < _sizeX; x++) {
        if (opaque[blocks[rowNegZ + x]] == 0 || opaque[blocks[rowPosZ + x]] == 0) {
          return false;
        }
      }
    }
    return true;
  }

  void _scanChunkCells(
    int chunkX,
    int chunkZ,
    TerrainQuadBuffer solid,
    TerrainQuadBuffer cutout,
    TerrainQuadBuffer glow,
  ) {
    final aos = _aos;
    final chunkTop = math.min(_topY, _sizeY - 1);
    lastSkippedSections = 0;
    final maxSection = chunkTop < 0 ? -1 : chunkTop >> 4;
    for (var sy = 0; sy <= maxSection; sy++) {
      final yBase = sy << 4;
      if (skipSections) {
        final flags = _sectionFlags[sy];
        if ((flags & terrainSectionEmpty) != 0) {
          lastSkippedSections++;
          continue;
        }
        if ((flags & terrainSectionAllSkippableOpaque) != 0 && _isSectionShellOpaque(yBase)) {
          lastSkippedSections++;
          continue;
        }
      }
      final yEnd = math.min(yBase + 15, chunkTop);
      for (var y = yBase; y <= yEnd; y++) {
        for (var z = 0; z < _sizeZ; z++) {
          for (var x = 0; x < _sizeX; x++) {
            final id = _blocks[terrainCellIndex(x, y, z)];
            if (id == _air) continue;
            final flags = _blockFlags[id];
            if ((flags & _flagNeedsPalette) == 0) {
              _emitCubeOrLiquidFaces(chunkX, chunkZ, x, y, z, id, flags, 0.0, 0.0, 0.0, 1.0, aos, glow);
              continue;
            }
            final br = palette[id * 4];
            final bg = palette[id * 4 + 1];
            final bb = palette[id * 4 + 2];
            final ba = palette[id * 4 + 3];

            if ((flags & _flagNonCube) != 0 &&
                _shapeEmitter.emitNonCube(
                  sh: shape[id],
                  id: id,
                  x: x,
                  y: y,
                  z: z,
                  br: br,
                  bg: bg,
                  bb: bb,
                  ba: ba,
                  aos: aos,
                  solid: solid,
                  cutout: cutout,
                )) {
              continue;
            }

            _emitCubeOrLiquidFaces(chunkX, chunkZ, x, y, z, id, flags, br, bg, bb, ba, aos, glow);
          }
        }
      }
    }
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void _emitCubeOrLiquidFaces(
    int chunkX,
    int chunkZ,
    int x,
    int y,
    int z,
    int id,
    int blockFlags,
    double br,
    double bg,
    double bb,
    double ba,
    List<int> aos,
    TerrainQuadBuffer glow,
  ) {
    final isLiquid = (blockFlags & _flagLiquidShape) != 0;
    final lowered = isLiquid && _at(x, y + 1, z) != id;
    final toLiquid = (blockFlags & _flagToLiquid) != 0;
    final glows = (blockFlags & _flagGlows) != 0;
    final keyed = id | (lowered ? terrainKeyLowered : 0) | (toLiquid ? terrainKeyLiquid : 0) | terrainKeyPresent;
    final at = ChunkSize.index(x, y, z);

    for (var f = 0; f < 6; f++) {
      final oxf = terrainFaceOffsets[f * 3];
      final oyf = terrainFaceOffsets[f * 3 + 1];
      final ozf = terrainFaceOffsets[f * 3 + 2];
      final ax = x + oxf;
      final ay = y + oyf;
      final az = z + ozf;
      if (ay < 0) continue;
      final nb = _at(ax, ay, az);
      if (nb != _air) {
        if (_opaque256[nb] != 0) continue;
        if (nb == id) continue;
        if (isLiquid && shape[nb] == terrainShapeLiquid) continue;
      }
      _lightUv(ax, ay, az);
      final k = f * 12;
      if (!isLiquid) {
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
          if (aos[i] < 3) _stats.aoVerts++;
        }
      } else {
        aos[0] = aos[1] = aos[2] = aos[3] = 3;
      }
      if (!glows) {
        _faces[f][at] =
            keyed | (_lsi << 8) | (_lbi << 12) | (aos[0] << 16) | (aos[1] << 18) | (aos[2] << 20) | (aos[3] << 22);
        final w = f == 0 || f == 1 ? y : (f == 2 || f == 3 ? x : z);
        _sliceActive[f * _sizeY + w] = 1;
        continue;
      }
      final vary = voxelTint(x + chunkX * _sizeX, y, z + chunkZ * _sizeZ);
      _stats.recordYBounds(y.toDouble(), y + 1.0);
      final packed = TerrainQuadRecord.packGreedy(
        x: x,
        y: y,
        z: z,
        du: 1,
        dv: 1,
        face: f,
        skyLight: _lsi,
        blockLight: 15,
        ao0: aos[0],
        ao1: aos[1],
        ao2: aos[2],
        ao3: aos[3],
        r: br * vary,
        g: bg * vary,
        b: bb * vary,
        a: ba,
        noVoxelTint: true,
      );
      glow.addQuad(packed.w0, packed.w1, packed.w2);
    }
  }

  ({Uint8List sky, Uint8List block}) _extractLightVolumes() {
    final skyOut = Uint8List(_chunkVolume);
    final blockOut = Uint8List(_chunkVolume);
    if (!lighting) {
      skyOut.fillRange(0, _chunkVolume, _maxLight);
      return (sky: skyOut, block: blockOut);
    }
    final limit = math.min(_topY, _sizeY - 1);
    for (var y = 0; y <= limit; y++) {
      for (var z = 0; z < _sizeZ; z++) {
        final dst = ChunkSize.index(0, y, z);
        final src = terrainCellIndex(0, y, z);
        skyOut.setRange(dst, dst + _sizeX, _sky, src);
        blockOut.setRange(dst, dst + _sizeX, _glow, src);
      }
    }
    final airStart = (limit + 1) * (_sizeX * _sizeZ);
    if (airStart < _chunkVolume) {
      skyOut.fillRange(airStart, _chunkVolume, _maxLight);
    }
    return (sky: skyOut, block: blockOut);
  }

  /// Builds packed 12-byte-per-quad streams + light volumes + cave visibility.
  TerrainChunkMesh buildPacked(int chunkX, int chunkZ, List<Uint8List?> ring) {
    if (ring.length != 9) throw ArgumentError.value(ring.length, 'ring', 'Expected 9 chunks in ring');
    if (ring[0] == null) throw ArgumentError.notNull('ring[0]');

    final watch = Stopwatch()..start();
    _stats.reset();

    _fillRing(ring);
    _lightSolver.compute(_scratch, topY: _topY, prevTopY: _scratch.prevTopY, fullSkySeed: fullSkySeed);
    final visibility = _visibilityBuilder.compute(
      _scratch,
      _opaque256,
      topY: _topY,
      skippableOpaque: _skippableOpaque256,
    );

    final solid = _solidOut..clear();
    final liquid = _liquidOut..clear();
    final cutout = _cutoutOut..clear();
    final glow = _glowOut..clear();

    _scanChunkCells(chunkX, chunkZ, solid, cutout, glow);
    mergeTerrainGreedyFaces(
      facesByDir: _faces,
      sliceActive: _sliceActive,
      palette: palette,
      solid: solid,
      liquid: liquid,
      stats: _stats,
      maxY: math.max(0, math.min(_topY + 1, _sizeY)),
    );
    _scratch.prevTopY = _topY;

    final light = _extractLightVolumes();
    watch.stop();
    return TerrainChunkMesh(
      solid.take(),
      liquid.take(),
      cutout.take(),
      glow.take(),
      sky: light.sky,
      block: light.block,
      sectionVisibility: visibility,
      minY: _stats.minQuadY.isFinite ? _stats.minQuadY : 0.0,
      maxY: _stats.maxQuadY.isFinite ? _stats.maxQuadY : 0.0,
      aoVerts: _stats.aoVerts,
      ms: watch.elapsedMicroseconds / 1000.0,
    );
  }

  /// Builds [TerrainChunkMesh] (also satisfying [ChunkMeshResult]) without
  /// eagerly decoding unpacked float arrays unless accessed.
  ChunkMeshResult build(int chunkX, int chunkZ, List<Uint8List?> ring) => buildPacked(chunkX, chunkZ, ring);
}
