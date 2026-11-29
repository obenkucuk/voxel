import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/chunk_size.dart';
import '../core/voxel_block_table.dart';
import '../core/voxel_render_shape.dart';
import 'terrain_quad_record.dart';

@pragma('vm:prefer-inline')
@pragma('dart2js:tryInline')
@pragma('wasm:prefer-inline')
int _axis3(int axis, int x, int y, int z) => axis == 0 ? x : (axis == 1 ? y : z);

/// Growable uint32 buffer reused across chunk builds on a worker isolate.
final class _U32 {
  Uint32List _d = Uint32List(4096 * 3);
  int length = 0;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  void addQuad(int w0, int w1, int w2) {
    if (length + 3 > _d.length) {
      final n = Uint32List(_d.length * 2);
      n.setAll(0, _d);
      _d = n;
    }
    _d[length] = w0;
    _d[length + 1] = w1;
    _d[length + 2] = w2;
    length += 3;
  }

  Uint32List take() => length == 0 ? Uint32List(0) : _d.sublist(0, length);

  void clear() => length = 0;
}

/// Alias highlighting this mesher's 12-byte open-world terrain pipeline.
typedef TerrainChunkMesher = ChunkMesher;

/// Builds [TerrainChunkMesh] / [ChunkMeshResult] from a [VoxelBlockTable].
extension VoxelBlockTableMesher on VoxelBlockTable {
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
  ChunkMesher({
    required this.palette,
    required this.shape,
    required Uint8List opaque,
    required this.emission,
    this.lighting = true,
    this.renderShapes,
  }) : _opaque256 = List<bool>.filled(256, true) {
    for (var i = 0; i < opaque.length && i < 255; i++) {
      _opaque256[i] = opaque[i] != 0;
    }
  }

  /// Lowered top height of a surface liquid cell with no matching liquid above.
  static const double liquidTop = 0.875;

  /// Strong emitter threshold routed to the unlit `glow` pass.
  static const int glowThreshold = 10;

  static const int _sizeX = ChunkSize.sizeX;
  static const int _sizeZ = ChunkSize.sizeZ;
  static const int _sizeY = ChunkSize.sizeY;
  static const int _pad = 16;

  // Power-of-two 64x64 horizontal slice with 1-cell sentinel border at index 0
  // and index 49 (`x + 17 in [1..48]`) so BFS neighbors at +/-1, +/-64 never
  // require X/Z bounds branches or modulo arithmetic.
  static const int _px = 64;
  static const int _pxShift = 6;
  static const int _layerShift = 12; // 64 * 64 = 4096
  static const int _layer = _px * _px;
  static const int _padVolume = _layer * _sizeY;
  static const int _limitCell = (_sizeY - 1) << _layerShift;
  static const int _chunkVolume = ChunkSize.volume;
  static const int _air = 0;
  static const int _sentinelId = 255;
  static const int _maxLight = 15;

  static const int _shapeCube = 0,
      _shapeCross = 1,
      _shapeLiquid = 2,
      _shapeTorch = 3,
      _shapeFlower = 4,
      _shapePanelZ = 5,
      _shapePanelX = 6,
      _shapeWallTorch = 7,
      _shapeSlab = 8,
      _shapeFence = 9,
      _shapeStairsN = 10,
      _shapeStairsE = 11,
      _shapeStairsS = 12,
      _shapeStairsW = 13,
      _shapeWire = 14,
      _shapeRailNs = 15,
      _shapeRailEw = 16,
      _shapeRailNe = 17,
      _shapeRailNw = 18,
      _shapeRailSe = 19,
      _shapeRailSw = 20,
      _shapeRailSlopeN = 21,
      _shapeRailSlopeE = 22,
      _shapeRailSlopeS = 23,
      _shapeRailSlopeW = 24,
      _shapeLadder = 25,
      _shapeCustom = 26;

  @visibleForTesting
  static const List<int> shapeIndices = [
    _shapeCube,
    _shapeCross,
    _shapeLiquid,
    _shapeTorch,
    _shapeFlower,
    _shapePanelZ,
    _shapePanelX,
    _shapeWallTorch,
    _shapeSlab,
    _shapeFence,
    _shapeStairsN,
    _shapeStairsE,
    _shapeStairsS,
    _shapeStairsW,
    _shapeWire,
    _shapeRailNs,
    _shapeRailEw,
    _shapeRailNe,
    _shapeRailNw,
    _shapeRailSe,
    _shapeRailSw,
    _shapeRailSlopeN,
    _shapeRailSlopeE,
    _shapeRailSlopeS,
    _shapeRailSlopeW,
    _shapeLadder,
  ];

  final Float32List palette;
  final Uint8List shape;
  final List<bool> _opaque256;
  final Uint8List emission;
  final bool lighting;
  final List<VoxelRenderShape>? renderShapes;

  static Uint8List? _tBlocks, _tSky, _tGlow, _tVisVisited;
  static Int32List? _tQueue;
  static Int16List? _tVisQueue;
  static List<Int32List>? _tFaces;
  static Uint8List? _tSliceActive;
  static final Uint8List _aoMergeMask = _buildAoMergeMask();

  Uint8List _blocks = Uint8List(0);
  Uint8List _sky = Uint8List(0);
  Uint8List _glow = Uint8List(0);
  Int32List _queue = Int32List(0);
  List<Int32List> _faces = const [];
  Uint8List _sliceActive = Uint8List(0);
  Uint8List _visVisited = Uint8List(0);
  Int16List _visQueue = Int16List(0);
  final List<int> _emitters = [];

  int _prevTopY = _sizeY - 1;
  int _topY = _sizeY - 1;
  int _aoVerts = 0;
  double _minQuadY = double.infinity;
  double _maxQuadY = double.negativeInfinity;

  final _U32 _solidOut = _U32();
  final _U32 _liquidOut = _U32();
  final _U32 _cutoutOut = _U32();
  final _U32 _glowOut = _U32();

  int _lsi = _maxLight;
  int _lbi = 0;

  /// Tests only: seeds the sky BFS from every lit cell instead of only side frontiers.
  @visibleForTesting
  static bool fullSkySeed = false;

  static const int _keyLowered = 1 << 24;
  static const int _keyLiquid = 1 << 25;
  static const int _keyPresent = 1 << 26;

  static const List<int> _normalAxis = [1, 1, 0, 0, 2, 2];
  static const List<int> _uAxis = [0, 0, 2, 2, 0, 0];
  static const List<int> _vAxis = [2, 2, 1, 1, 1, 1];
  static const List<int> _axisSize = [_sizeX, _sizeY, _sizeZ];
  static const List<int> _axisStride = [1, _sizeX * _sizeZ, _sizeX];

  static const List<int> _faceVerts = [
    0, 1, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, // +Y
    0, 0, 0, 0, 0, 1, 1, 0, 1, 1, 0, 0, // -Y
    1, 0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, // +X
    0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, // -X
    0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, 1, // +Z
    0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, // -Z
  ];
  static const List<int> _faceOffsets = [0, 1, 0, 0, -1, 0, 1, 0, 0, -1, 0, 0, 0, 0, 1, 0, 0, -1];

  static const List<int> _visPairBit = [
    -1, 0, 1, 2, 3, 4, // from 0 (-Y)
    0, -1, 5, 6, 7, 8, // from 1 (+Y)
    1, 5, -1, 9, 10, 11, // from 2 (-X)
    2, 6, 9, -1, 12, 13, // from 3 (+X)
    3, 7, 10, 12, -1, 14, // from 4 (-Z)
    4, 8, 11, 13, 14, -1, // from 5 (+Z)
  ];

  static Uint8List _buildAoMergeMask() {
    final table = Uint8List(6 * 256);
    for (var f = 0; f < 6; f++) {
      final k = f * 12;
      final u = _uAxis[f];
      final v = _vAxis[f];
      for (var ao = 0; ao < 256; ao++) {
        bool merges(int axis, int other) {
          for (var i = 0; i < 4; i++) {
            for (var j = i + 1; j < 4; j++) {
              if (_faceVerts[k + i * 3 + axis] == _faceVerts[k + j * 3 + axis]) continue;
              if (_faceVerts[k + i * 3 + other] != _faceVerts[k + j * 3 + other]) continue;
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

  static int _p(int x, int y, int z) => (x + 17) | ((z + 17) << _pxShift) | (y << _layerShift);

  static bool _outside(int x, int z) => x < -_pad || x >= _sizeX + _pad || z < -_pad || z >= _sizeZ + _pad;

  void _bindBuffers() {
    if (_tBlocks == null) {
      final b = Uint8List(_padVolume);
      for (var y = 0; y < _sizeY; y++) {
        final base = y << _layerShift;
        b.fillRange(base, base + 50, _sentinelId);
        b.fillRange(base + 49 * _px, base + 49 * _px + 50, _sentinelId);
        for (var rz = 1; rz <= 48; rz++) {
          b[base + (rz << _pxShift)] = _sentinelId;
          b[base + (rz << _pxShift) + 49] = _sentinelId;
        }
      }
      _tBlocks = b;
    }
    _blocks = _tBlocks!;
    _sky = _tSky ??= Uint8List(_padVolume);
    _glow = _tGlow ??= Uint8List(_padVolume);
    _queue = _tQueue ??= Int32List(_padVolume * 2);
    _faces = _tFaces ??= [for (var f = 0; f < 6; f++) Int32List(_chunkVolume)];
    _sliceActive = _tSliceActive ??= Uint8List(6 * _sizeY);
    _visVisited = _tVisVisited ??= Uint8List(4096);
    _visQueue = _tVisQueue ??= Int16List(4096);
  }

  int _at(int x, int y, int z) {
    if (y < 0 || y >= _sizeY || _outside(x, z)) return _air;
    return _blocks[_p(x, y, z)];
  }

  bool _opaqueAt(int x, int y, int z) {
    if (y < 0) return true;
    if (y >= _sizeY || _outside(x, z)) return false;
    return _opaque256[_blocks[_p(x, y, z)]];
  }

  void _fill(List<Uint8List?> ring) {
    // Copy each of the 9 chunks in ChunkStreamer.ring order and track topY.
    _copyChunk(ring[0], 0, 0);
    _copyChunk(ring[1], -_sizeX, 0);
    _copyChunk(ring[2], _sizeX, 0);
    _copyChunk(ring[3], 0, -_sizeZ);
    _copyChunk(ring[4], 0, _sizeZ);
    _copyChunk(ring[5], -_sizeX, -_sizeZ);
    _copyChunk(ring[6], _sizeX, -_sizeZ);
    _copyChunk(ring[7], -_sizeX, _sizeZ);
    _copyChunk(ring[8], _sizeX, _sizeZ);

    // Find highest non-air layer across the 48x48 copied patch.
    var topY = _sizeY - 1;
    while (topY >= 0) {
      final base = topY << _layerShift;
      var any = false;
      for (var z = 1; z <= 48; z++) {
        final row = base + (z << _pxShift);
        for (var x = row + 1; x <= row + 48; x++) {
          if (_blocks[x] != _air) {
            any = true;
            break;
          }
        }
        if (any) break;
      }
      if (any) break;
      topY--;
    }
    _topY = topY;
  }

  void _copyChunk(Uint8List? vol, int ox, int oz) {
    if (vol == null || vol.length < _chunkVolume) {
      for (var y = 0; y <= _prevTopY; y++) {
        for (var z = 0; z < _sizeZ; z++) {
          final dst = _p(ox, y, oz + z);
          _blocks.fillRange(dst, dst + _sizeX, 0);
        }
      }
      return;
    }
    for (var y = 0; y < _sizeY; y++) {
      for (var z = 0; z < _sizeZ; z++) {
        final dst = _p(ox, y, oz + z);
        _blocks.setRange(dst, dst + _sizeX, vol, ChunkSize.index(0, y, z));
      }
    }
  }

  void _computeLight() {
    final clearLimit = math.max(_topY, _prevTopY);
    final clearEnd = (clearLimit + 1) << _layerShift;
    _glow.fillRange(0, clearEnd, 0);
    _emitters.clear();

    if (!lighting) {
      _sky.fillRange(0, _padVolume, _maxLight);
      return;
    }

    final activeTop = fullSkySeed ? _sizeY - 1 : _topY;
    final seedEnd = (activeTop + 1) << _layerShift;
    _sky.fillRange(0, seedEnd, 0);
    if (seedEnd < _padVolume) {
      _sky.fillRange(seedEnd, _padVolume, _maxLight);
    }

    var tail = 0;
    for (var z = -_pad; z < _sizeZ + _pad; z++) {
      for (var x = -_pad; x < _sizeX + _pad; x++) {
        var level = _maxLight;
        for (var y = activeTop; y >= 0; y--) {
          final cell = _p(x, y, z);
          final id = _blocks[cell];
          if (id != _air) {
            final e = id < emission.length ? emission[id] : 0;
            if (e > 0) {
              _glow[cell] = e;
              _emitters.add(cell);
            }
            if (_opaque256[id]) {
              level = 0;
              continue;
            }
            if (shape[id] == _shapeLiquid) level = math.max(0, level - 2);
          }
          _sky[cell] = level;
          if (fullSkySeed && level > 1) _queue[tail++] = cell;
        }
      }
    }

    if (!fullSkySeed) {
      const hiX = _sizeX + _pad - 1;
      const hiZ = _sizeZ + _pad - 1;
      for (var y = 0; y <= _topY; y++) {
        for (var z = -_pad; z <= hiZ; z++) {
          var cell = _p(-_pad, y, z);
          for (var x = -_pad; x <= hiX; x++, cell++) {
            final level = _sky[cell];
            if (level <= 1) continue;
            final need = level - 1;
            if ((x > -_pad && _sky[cell - 1] < need) ||
                (x < hiX && _sky[cell + 1] < need) ||
                (z > -_pad && _sky[cell - _px] < need) ||
                (z < hiZ && _sky[cell + _px] < need)) {
              _queue[tail++] = cell;
            }
          }
        }
      }
    }

    _spread(_sky, tail);
    if (_emitters.isNotEmpty) {
      tail = 0;
      for (final c in _emitters) {
        _queue[tail++] = c;
      }
      _spread(_glow, tail);
    }
  }

  /// Branch-reduced 64x64x128 shift-addressed light propagation.
  /// Horizontal bounds are enforced by `_opaque256[_sentinelId] == true` in 1 load.
  void _spread(Uint8List light, int tail) {
    final blocks = _blocks;
    final opaque = _opaque256;
    final shapes = shape;
    final queue = _queue;
    final queueCap = queue.length;
    for (var head = 0; head < tail; head++) {
      final cell = queue[head];
      final level = light[cell];
      if (level <= 1) continue;
      final dec1 = level - 1;

      // +X
      var n = cell + 1;
      var nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == _shapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // -X
      n = cell - 1;
      nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == _shapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // +Z
      n = cell + _px;
      nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == _shapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // -Z
      n = cell - _px;
      nid = blocks[n];
      if (!opaque[nid]) {
        final nextLevel = shapes[nid] == _shapeLiquid ? level - 2 : dec1;
        if (light[n] < nextLevel) {
          light[n] = nextLevel;
          if (tail < queueCap) queue[tail++] = n;
        }
      }
      // +Y
      if (cell < _limitCell) {
        n = cell + _layer;
        nid = blocks[n];
        if (!opaque[nid]) {
          final nextLevel = shapes[nid] == _shapeLiquid ? level - 2 : dec1;
          if (light[n] < nextLevel) {
            light[n] = nextLevel;
            if (tail < queueCap) queue[tail++] = n;
          }
        }
      }
      // -Y
      if (cell >= _layer) {
        n = cell - _layer;
        nid = blocks[n];
        if (!opaque[nid]) {
          final nextLevel = shapes[nid] == _shapeLiquid ? level - 2 : dec1;
          if (light[n] < nextLevel) {
            light[n] = nextLevel;
            if (tail < queueCap) queue[tail++] = n;
          }
        }
      }
    }
  }

  void _lightUv(int x, int y, int z) {
    if (y >= _sizeY) {
      _lsi = _maxLight;
      _lbi = 0;
    } else if (y < 0) {
      _lsi = 0;
      _lbi = 0;
    } else {
      final c = _p(x, y, z);
      _lsi = _sky[c];
      _lbi = _glow[c];
    }
  }

  static int _u32(int v) => v & 0xFFFFFFFF;

  /// Deterministic per-cell colour multiplier (`0.93..1.07`) matching
  /// `terrain.frag`'s `VoxelTint()`.
  static double voxelTint(int x, int y, int z) {
    var h = _u32(x * 73856093) ^ _u32(y * 19349663) ^ _u32(z * 83492791);
    h ^= h >> 13;
    h = _u32(h * 0x5bd1e995);
    h ^= h >> 15;
    return 0.93 + (h % 1000) / 1000.0 * 0.14;
  }

  static int _ao(int side1, int side2, int corner) {
    if (side1 == 1 && side2 == 1) return 0;
    return 3 - (side1 + side2 + corner);
  }

  void _recordYBounds(double y0, double y1) {
    if (y0 < _minQuadY) _minQuadY = y0;
    if (y1 > _maxQuadY) _maxQuadY = y1;
  }

  void _merge(_U32 solid, _U32 liquid) {
    final cell = Int32List(3);
    final activeBase = _sliceActive;
    for (var f = 0; f < 6; f++) {
      final faces = _faces[f];
      final n = _normalAxis[f];
      final u = _uAxis[f];
      final v = _vAxis[f];
      final nu = _axisSize[u];
      final nv = _axisSize[v];
      final su = _axisStride[u];
      final sv = _axisStride[v];
      final sn = _axisStride[n];
      final aoTableBase = f << 8;
      final maxMergeV = math.min(nv, 64);

      for (var w = 0; w < _axisSize[n]; w++) {
        if (activeBase[f * _sizeY + w] == 0) continue;
        activeBase[f * _sizeY + w] = 0;
        for (var b = 0; b < nv; b++) {
          for (var a = 0; a < nu; a++) {
            final at = w * sn + b * sv + a * su;
            final key = faces[at];
            if (key == 0) continue;

            final aoBits = (key >> 16) & 255;
            final mergeMask = _aoMergeMask[aoTableBase | aoBits];
            var width = 1;
            if ((mergeMask & 1) != 0) {
              while (a + width < nu && faces[at + width * su] == key) {
                width++;
              }
            }
            var height = 1;
            if ((key & _keyLowered) == 0 && (mergeMask & 2) != 0) {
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
            cell[n] = w;
            cell[u] = a;
            cell[v] = b;
            _emitGreedyQuad((key & _keyLiquid) != 0 ? liquid : solid, f, key, cell[0], cell[1], cell[2], width, height);
          }
        }
      }
    }
  }

  void _emitGreedyQuad(_U32 out, int f, int key, int x, int y, int z, int du, int dv) {
    final id = key & 0xFF;
    final ls = (key >> 8) & 15;
    final lb = (key >> 12) & 15;
    final ao0 = (key >> 16) & 3;
    final ao1 = (key >> 18) & 3;
    final ao2 = (key >> 20) & 3;
    final ao3 = (key >> 22) & 3;
    final lowered = (key & _keyLowered) != 0;

    final r = palette[id * 4];
    final g = palette[id * 4 + 1];
    final b = palette[id * 4 + 2];
    final a = palette[id * 4 + 3];

    final spanY = f >= 2 ? dv : 1;
    final top = lowered ? liquidTop : 1.0;
    final yMax = y + (spanY - 1) + top;
    _recordYBounds(y.toDouble(), yMax);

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

  void _emitSubBox16(
    _U32 s,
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
    _recordYBounds(y + y0 / 16.0, y + y1 / 16.0);

    for (var f = 0; f < 6; f++) {
      if ((skipMask & (1 << f)) != 0) continue;
      final oxf = _faceOffsets[f * 3];
      final oyf = _faceOffsets[f * 3 + 1];
      final ozf = _faceOffsets[f * 3 + 2];
      final positive = (oxf + oyf + ozf) > 0;
      final n = _normalAxis[f];
      final u = _uAxis[f];
      final v = _vAxis[f];
      final w16 = positive ? _axis3(n, uHi0, uHi1, uHi2) : _axis3(n, uLo0, uLo1, uLo2);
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
          if (_opaque256[nb]) continue;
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
          final sx = _faceVerts[k + i * 3] == 0 ? -1 : 1;
          final sy = _faceVerts[k + i * 3 + 1] == 0 ? -1 : 1;
          final sz = _faceVerts[k + i * 3 + 2] == 0 ? -1 : 1;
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
          aos[i] = _ao(s1, s2, cr);
          if (aos[i] < 3) _aoVerts++;
        }
      } else {
        aos[0] = aos[1] = aos[2] = aos[3] = 3;
      }

      final u0 = _axis3(u, uLo0, uLo1, uLo2).clamp(0, 15);
      final v0 = _axis3(v, uLo0, uLo1, uLo2).clamp(0, 15);
      final du = (_axis3(u, uHi0, uHi1, uHi2) - u0).clamp(1, 16);
      final dv = (_axis3(v, uHi0, uHi1, uHi2) - v0).clamp(1, 16);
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
    _U32 s,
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
    _recordYBounds(y + y0 / 16.0, y + y1 / 16.0);
    for (var f = 0; f < 6; f++) {
      final n = _normalAxis[f];
      final u = _uAxis[f];
      final v = _vAxis[f];
      final positive = (_faceOffsets[f * 3] + _faceOffsets[f * 3 + 1] + _faceOffsets[f * 3 + 2]) > 0;
      final w16 = positive ? _axis3(n, x1, y1, z1) : _axis3(n, x0, y0, z0);
      final u0 = _axis3(u, x0, y0, z0).clamp(0, 15);
      final v0 = _axis3(v, x0, y0, z0).clamp(0, 15);
      final du = (_axis3(u, x1, y1, z1) - u0).clamp(1, 16);
      final dv = (_axis3(v, x1, y1, z1) - v0).clamp(1, 16);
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

  void _ladder(_U32 solid, int x, int y, int z, double br, double bg, double bb) {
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

    bar(3, 0, 0, 5, 2, 16, br, bg, bb);
    bar(11, 0, 0, 13, 2, 16, br, bg, bb);
    final rr = br * 0.78;
    final rg = bg * 0.78;
    final rb = bb * 0.78;
    for (var i = 0; i < 4; i++) {
      final ry = 2 + i * 4;
      bar(3, 1, ry, 13, 3, ry + 2, rr, rg, rb);
    }
  }

  void _rail(_U32 solid, int x, int y, int z, int id, int sh, List<int> aos, double br, double bg, double bb) {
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

    if (sh == _shapeRailNs) {
      tieZ(3, 0);
      tieZ(12, 0);
      barsZ(0, 16, 0);
    } else if (sh == _shapeRailEw) {
      tieX(3, 0);
      tieX(12, 0);
      barsX(0, 16, 0);
    } else if (sh == _shapeRailNe) {
      tieZ(3, 0);
      tieX(12, 0);
      barsZ(0, 8, 0);
      barsX(8, 16, 0);
    } else if (sh == _shapeRailNw) {
      tieZ(3, 0);
      tieX(3, 0);
      barsZ(0, 8, 0);
      barsX(0, 8, 0);
    } else if (sh == _shapeRailSe) {
      tieZ(12, 0);
      tieX(12, 0);
      barsZ(8, 16, 0);
      barsX(8, 16, 0);
    } else if (sh == _shapeRailSw) {
      tieZ(12, 0);
      tieX(3, 0);
      barsZ(8, 16, 0);
      barsX(0, 8, 0);
    } else {
      for (var i = 0; i < 4; i++) {
        final lo = i * 4;
        final hi = lo + 4;
        final yo = i * 4;
        if (sh == _shapeRailSlopeE) {
          tieX(lo + 2, yo);
          barsX(lo, hi, yo);
        } else if (sh == _shapeRailSlopeW) {
          tieX(16 - lo - 2, yo);
          barsX(16 - hi, 16 - lo, yo);
        } else if (sh == _shapeRailSlopeS) {
          tieZ(lo + 2, yo);
          barsZ(lo, hi, yo);
        } else {
          tieZ(16 - lo - 2, yo);
          barsZ(16 - hi, 16 - lo, yo);
        }
      }
    }
  }

  void _fence(_U32 solid, int x, int y, int z, int id, List<int> aos, double br, double bg, double bb) {
    const cullSame = true;
    const p0 = 6;
    const p1 = 10;
    const r0 = 7;
    const r1 = 9;
    _emitSubBox16(solid, x, y, z, id, cullSame, aos, p0, 0, p0, p1, 16, p1, br, bg, bb);

    bool joins(int dx, int dz) {
      final n = _at(x + dx, y, z + dz);
      return n != _air && (_opaque256[n] || shape[n] == _shapeFence);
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

  void _customSubBoxes(
    _U32 solid,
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
        r = _srgbByteToLinear((ov >>> 16) & 0xFF);
        g = _srgbByteToLinear((ov >>> 8) & 0xFF);
        bl = _srgbByteToLinear(ov & 0xFF);
      }
      _emitSubBox16(solid, x, y, z, id, true, aos, b.minX, b.minY, b.minZ, b.maxX, b.maxY, b.maxZ, r, g, bl, ba: a);
    }
  }

  static double _srgbByteToLinear(int c) {
    final s = c / 255.0;
    return s <= 0.04045 ? s / 12.92 : math.pow((s + 0.055) / 1.055, 2.4).toDouble();
  }

  /// Computes 15-bit face-connectivity masks (Tommaso Checchi cave culling) for
  /// each of the 8 `16³` sections (`sy = 0..7`) of chunk `(0..15, 0..127, 0..15)`.
  Uint16List _computeSectionVisibility() {
    final result = Uint16List(8);
    final visited = _visVisited;
    final queue = _visQueue;
    final blocks = _blocks;
    final opaque = _opaque256;

    for (var sy = 0; sy < 8; sy++) {
      final yBase = sy * 16;
      if (yBase > _topY) {
        result[sy] = 0x7FFF;
        continue;
      }

      var opaqueCount = 0;
      for (var ly = 0; ly < 16; ly++) {
        final y = yBase + ly;
        for (var lz = 0; lz < 16; lz++) {
          final row = _p(0, y, lz);
          for (var lx = 0; lx < 16; lx++) {
            if (opaque[blocks[row + lx]]) opaqueCount++;
          }
        }
      }
      if (opaqueCount == 4096) {
        result[sy] = 0;
        continue;
      }
      if (opaqueCount == 0) {
        result[sy] = 0x7FFF;
        continue;
      }

      visited.fillRange(0, 4096, 0);
      var visMask = 0;

      for (var idx = 0; idx < 4096; idx++) {
        if (visited[idx] != 0) continue;
        final sx = idx & 15;
        final sz = (idx >> 4) & 15;
        final sLocalY = idx >> 8;
        if (opaque[blocks[_p(sx, yBase + sLocalY, sz)]]) continue;

        visited[idx] = 1;
        var head = 0;
        var tail = 0;
        queue[tail++] = idx;
        var touches = 0;

        while (head < tail) {
          final cur = queue[head++];
          final cx = cur & 15;
          final cz = (cur >> 4) & 15;
          final cy = cur >> 8;

          if (cy == 0) touches |= 1 << 0;
          if (cy == 15) touches |= 1 << 1;
          if (cx == 0) touches |= 1 << 2;
          if (cx == 15) touches |= 1 << 3;
          if (cz == 0) touches |= 1 << 4;
          if (cz == 15) touches |= 1 << 5;

          if (cx > 0) {
            final next = cur - 1;
            if (visited[next] == 0 && !opaque[blocks[_p(cx - 1, yBase + cy, cz)]]) {
              visited[next] = 1;
              queue[tail++] = next;
            }
          }
          if (cx < 15) {
            final next = cur + 1;
            if (visited[next] == 0 && !opaque[blocks[_p(cx + 1, yBase + cy, cz)]]) {
              visited[next] = 1;
              queue[tail++] = next;
            }
          }
          if (cz > 0) {
            final next = cur - 16;
            if (visited[next] == 0 && !opaque[blocks[_p(cx, yBase + cy, cz - 1)]]) {
              visited[next] = 1;
              queue[tail++] = next;
            }
          }
          if (cz < 15) {
            final next = cur + 16;
            if (visited[next] == 0 && !opaque[blocks[_p(cx, yBase + cy, cz + 1)]]) {
              visited[next] = 1;
              queue[tail++] = next;
            }
          }
          if (cy > 0) {
            final next = cur - 256;
            if (visited[next] == 0 && !opaque[blocks[_p(cx, yBase + cy - 1, cz)]]) {
              visited[next] = 1;
              queue[tail++] = next;
            }
          }
          if (cy < 15) {
            final next = cur + 256;
            if (visited[next] == 0 && !opaque[blocks[_p(cx, yBase + cy + 1, cz)]]) {
              visited[next] = 1;
              queue[tail++] = next;
            }
          }
        }

        if (touches != 0) {
          for (var a = 0; a < 6; a++) {
            if ((touches & (1 << a)) == 0) continue;
            for (var b = a + 1; b < 6; b++) {
              if ((touches & (1 << b)) == 0) continue;
              visMask |= 1 << _visPairBit[a * 6 + b];
            }
          }
        }
      }
      result[sy] = visMask;
    }
    return result;
  }

  /// No-neighbour helper for isolated chunk testing.
  static const List<Uint8List?> noNeighbours = [null, null, null, null, null, null, null, null];

  /// Builds packed 12-byte-per-quad streams + light volumes + cave visibility.
  TerrainChunkMesh buildPacked(int chunkX, int chunkZ, List<Uint8List?> ring) {
    if (ring.length != 9) throw ArgumentError.value(ring.length, 'ring', 'Expected 9 chunks in ring');
    final c = ring[0];
    if (c == null) throw ArgumentError.notNull('ring[0]');

    final watch = Stopwatch()..start();
    _bindBuffers();
    _aoVerts = 0;
    _minQuadY = double.infinity;
    _maxQuadY = double.negativeInfinity;

    _fill(ring);
    _computeLight();
    final visibility = _computeSectionVisibility();

    final solid = _solidOut..clear();
    final liquid = _liquidOut..clear();
    final cutout = _cutoutOut..clear();
    final glow = _glowOut..clear();
    final aos = List<int>.filled(4, 0);

    final chunkTop = math.min(_topY, _sizeY - 1);
    for (var y = 0; y <= chunkTop; y++) {
      for (var z = 0; z < _sizeZ; z++) {
        for (var x = 0; x < _sizeX; x++) {
          final id = _blocks[_p(x, y, z)];
          if (id == _air) continue;
          final sh = shape[id];
          final br = palette[id * 4];
          final bg = palette[id * 4 + 1];
          final bb = palette[id * 4 + 2];
          final ba = palette[id * 4 + 3];

          if (sh == _shapeCross || sh == _shapeFlower) {
            _lightUv(x, y, z);
            final ls = _lsi;
            final lb = _lbi;
            final jxIndex = (x * 7 + z * 13 + y) % 5;
            final jzIndex = (x * 3 + z * 11) % 5;
            if (sh == _shapeCross) {
              final heightCentis = 55 + ((x + z) % 3) * 10;
              _recordYBounds(y.toDouble(), y + heightCentis / 100.0);
              for (var k = 0; k < 2; k++) {
                final fBlade = 6 + k;
                final front = TerrainQuadRecord.packPlantBlade(
                  x: x,
                  y: y,
                  z: z,
                  face: fBlade,
                  halfWidthCentis: 28,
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
                  halfWidthCentis: 28,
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
            } else {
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
              _emitFlatSubBox(
                cutout,
                x,
                y,
                z,
                c0x - 2,
                6,
                c0z - 2,
                c0x + 2,
                10,
                c0z + 2,
                br,
                bg,
                bb,
                br,
                bg,
                bb,
                ls,
                lb,
                ls,
                lb,
              );
            }
            continue;
          }

          if (sh == _shapeTorch) {
            _lightUv(x, y, z);
            _emitFlatSubBox(
              solid,
              x,
              y,
              z,
              6,
              0,
              6,
              10,
              10,
              10,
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
            continue;
          }

          if (sh == _shapeLadder) {
            _ladder(solid, x, y, z, br, bg, bb);
            continue;
          }

          if (sh == _shapePanelZ || sh == _shapePanelX || sh == _shapeWallTorch) {
            _lightUv(x, y, z);
            final ls = _lsi;
            final lb = _lbi;
            if (sh == _shapeWallTorch) {
              int lx, ly, lz, hx, hy, hz;
              if (_opaqueAt(x - 1, y, z)) {
                lx = 0;
                ly = 5;
                lz = 6;
                hx = 3;
                hy = 14;
                hz = 10;
              } else if (_opaqueAt(x + 1, y, z)) {
                lx = 13;
                ly = 5;
                lz = 6;
                hx = 16;
                hy = 14;
                hz = 10;
              } else if (_opaqueAt(x, y, z - 1)) {
                lx = 6;
                ly = 5;
                lz = 0;
                hx = 10;
                hy = 14;
                hz = 3;
              } else {
                lx = 6;
                ly = 5;
                lz = 13;
                hx = 10;
                hy = 14;
                hz = 16;
              }
              _emitFlatSubBox(solid, x, y, z, lx, ly, lz, hx, hy, hz, br, bg, bb, 0.45, 0.32, 0.18, 0, 15, 0, 15);
            } else {
              const t = 3;
              const kr = 0.85;
              const kg = 0.75;
              const kb = 0.35;
              if (sh == _shapePanelZ) {
                _emitFlatSubBox(solid, x, y, z, 0, 0, 0, 16, 16, t, br, bg, bb, br, bg, bb, ls, lb, ls, lb);
                _emitFlatSubBox(solid, x, y, z, 12, 7, -1, 15, 9, t + 1, kr, kg, kb, kr, kg, kb, ls, lb, ls, lb);
              } else {
                _emitFlatSubBox(solid, x, y, z, 0, 0, 0, t, 16, 16, br, bg, bb, br, bg, bb, ls, lb, ls, lb);
                _emitFlatSubBox(solid, x, y, z, -1, 7, 12, t + 1, 9, 15, kr, kg, kb, kr, kg, kb, ls, lb, ls, lb);
              }
            }
            continue;
          }

          final isRail = sh >= _shapeRailNs && sh <= _shapeRailSlopeW;
          if ((sh >= _shapeSlab && sh <= _shapeStairsW) || sh == _shapeWire || isRail) {
            final cullSame = sh == _shapeSlab || sh == _shapeFence || isRail;
            if (isRail) {
              _rail(solid, x, y, z, id, sh, aos, br, bg, bb);
            } else if (sh == _shapeSlab) {
              _emitSubBox16(solid, x, y, z, id, cullSame, aos, 0, 0, 0, 16, 8, 16, br, bg, bb);
            } else if (sh == _shapeWire) {
              _emitSubBox16(solid, x, y, z, id, cullSame, aos, 0, 0, 0, 16, 2, 16, br, bg, bb);
            } else if (sh == _shapeFence) {
              _fence(solid, x, y, z, id, aos, br, bg, bb);
            } else {
              _emitSubBox16(solid, x, y, z, id, cullSame, aos, 0, 0, 0, 16, 8, 16, br, bg, bb);
              int slx, sly, slz, shx, shy, shz;
              if (sh == _shapeStairsN) {
                slx = 0;
                sly = 8;
                slz = 0;
                shx = 16;
                shy = 16;
                shz = 8;
              } else if (sh == _shapeStairsS) {
                slx = 0;
                sly = 8;
                slz = 8;
                shx = 16;
                shy = 16;
                shz = 16;
              } else if (sh == _shapeStairsE) {
                slx = 8;
                sly = 8;
                slz = 0;
                shx = 16;
                shy = 16;
                shz = 16;
              } else {
                slx = 0;
                sly = 8;
                slz = 0;
                shx = 8;
                shy = 16;
                shz = 16;
              }
              _emitSubBox16(
                solid,
                x,
                y,
                z,
                id,
                cullSame,
                aos,
                slx,
                sly,
                slz,
                shx,
                shy,
                shz,
                br,
                bg,
                bb,
                skipMask: 1 << 1,
              );
            }
            continue;
          }

          if (sh == _shapeCustom) {
            final custom = renderShapes != null && id < renderShapes!.length ? renderShapes![id] : null;
            if (custom != null && custom.subBoxes.isNotEmpty) {
              _customSubBoxes(solid, x, y, z, id, custom.subBoxes, aos, br, bg, bb, ba);
              continue;
            }
          }

          final isLiquid = sh == _shapeLiquid;
          final lowered = isLiquid && _at(x, y + 1, z) != id;
          final toLiquid = isLiquid || ba < 0.99;
          final glows = !toLiquid && id < emission.length && emission[id] >= glowThreshold;
          final keyed = id | (lowered ? _keyLowered : 0) | (toLiquid ? _keyLiquid : 0) | _keyPresent;
          final at = ChunkSize.index(x, y, z);

          for (var f = 0; f < 6; f++) {
            final oxf = _faceOffsets[f * 3];
            final oyf = _faceOffsets[f * 3 + 1];
            final ozf = _faceOffsets[f * 3 + 2];
            final ax = x + oxf;
            final ay = y + oyf;
            final az = z + ozf;
            if (ay < 0) continue;
            final nb = _at(ax, ay, az);
            if (nb != _air) {
              if (_opaque256[nb]) continue;
              if (nb == id) continue;
              if (isLiquid && shape[nb] == _shapeLiquid) continue;
            }
            _lightUv(ax, ay, az);
            final k = f * 12;
            if (!isLiquid) {
              for (var i = 0; i < 4; i++) {
                final sx = _faceVerts[k + i * 3] == 0 ? -1 : 1;
                final sy = _faceVerts[k + i * 3 + 1] == 0 ? -1 : 1;
                final sz = _faceVerts[k + i * 3 + 2] == 0 ? -1 : 1;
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
                aos[i] = _ao(s1, s2, cr);
                if (aos[i] < 3) _aoVerts++;
              }
            } else {
              aos[0] = aos[1] = aos[2] = aos[3] = 3;
            }
            if (!glows) {
              _faces[f][at] =
                  keyed |
                  (_lsi << 8) |
                  (_lbi << 12) |
                  (aos[0] << 16) |
                  (aos[1] << 18) |
                  (aos[2] << 20) |
                  (aos[3] << 22);
              final w = f == 0 || f == 1 ? y : (f == 2 || f == 3 ? x : z);
              _sliceActive[f * _sizeY + w] = 1;
              continue;
            }
            final vary = voxelTint(x + chunkX * _sizeX, y, z + chunkZ * _sizeZ);
            _recordYBounds(y.toDouble(), y + 1.0);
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
      }
    }

    _merge(solid, liquid);
    _prevTopY = _topY;

    final skyOut = Uint8List(_chunkVolume);
    final blockOut = Uint8List(_chunkVolume);
    for (var y = 0; y < _sizeY; y++) {
      for (var z = 0; z < _sizeZ; z++) {
        final dst = ChunkSize.index(0, y, z);
        final src = _p(0, y, z);
        skyOut.setRange(dst, dst + _sizeX, _sky, src);
        blockOut.setRange(dst, dst + _sizeX, _glow, src);
      }
    }
    watch.stop();
    return TerrainChunkMesh(
      solid.take(),
      liquid.take(),
      cutout.take(),
      glow.take(),
      sky: skyOut,
      block: blockOut,
      sectionVisibility: visibility,
      minY: _minQuadY.isFinite ? _minQuadY : 0.0,
      maxY: _maxQuadY.isFinite ? _maxQuadY : 0.0,
      aoVerts: _aoVerts,
      ms: watch.elapsedMicroseconds / 1000.0,
    );
  }

  /// Builds [TerrainChunkMesh] (also satisfying [ChunkMeshResult]) without
  /// eagerly decoding unpacked float arrays unless accessed.
  ChunkMeshResult build(int chunkX, int chunkZ, List<Uint8List?> ring) => buildPacked(chunkX, chunkZ, ring);
}
