import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/chunk_size.dart';
import '../noise/fast_noise_lite.dart';

/// Caves carved out of the ground by two 3D noises sampled on a `4 × 4 × 4`
/// world lattice and trilinearly interpolated: cheese caves anywhere in the
/// rock, wider caverns in the deep, and cave mouths near the surface only where
/// the cave noise runs strong. Pure in world position, so every chunk agrees
/// seamlessly across borders.
final class CaveCarver {
  /// A carver over [cave] and [cavern] noise with the default shape.
  CaveCarver({
    required this.cave,
    required this.cavern,
    required this.seaLevel,
    this.caveThreshold = 0.44,
    this.minDepth = 3,
    this.cavernBelowY = 40,
    this.cavernThreshold = 0.55,
    this.cavernMinDepth = 6,
    this.mouthThreshold = 0.60,
    this.mouthAboveSea = 2,
  });

  /// The cheese-cave field, sampled with y stretched by 1.5.
  final FastNoiseLite cave;

  /// The cavern field, sampled with y stretched by 2.
  final FastNoiseLite cavern;

  /// Mouths open only on ground higher than this plus [mouthAboveSea].
  final int seaLevel;

  /// Cave noise above this opens a cave...
  final double caveThreshold;

  /// ...deeper than this many blocks under the surface.
  final int minDepth;

  /// Caverns only below this height...
  final int cavernBelowY;

  /// ...where the cavern noise is above this...
  final double cavernThreshold;

  /// ...deeper than this.
  final int cavernMinDepth;

  /// Cave noise above this opens a mouth in the top [minDepth] blocks.
  final double mouthThreshold;

  /// See [seaLevel].
  final int mouthAboveSea;

  static double _sampleTrilinear(FastNoiseLite noise, int wx, int wy, int wz, double yScale) {
    final lx = wx & 3;
    final ly = wy & 3;
    final lz = wz & 3;
    if (lx == 0 && ly == 0 && lz == 0) {
      return noise.getNoise3(wx.toDouble(), wy * yScale, wz.toDouble());
    }
    final x0 = wx - lx;
    final y0 = wy - ly;
    final z0 = wz - lz;
    final xd0 = x0.toDouble();
    final xd1 = (x0 + 4).toDouble();
    final yd0 = y0 * yScale;
    final yd1 = (y0 + 4) * yScale;
    final zd0 = z0.toDouble();
    final zd1 = (z0 + 4).toDouble();

    final c000 = noise.getNoise3(xd0, yd0, zd0);
    final c100 = noise.getNoise3(xd1, yd0, zd0);
    final c010 = noise.getNoise3(xd0, yd1, zd0);
    final c110 = noise.getNoise3(xd1, yd1, zd0);
    final c001 = noise.getNoise3(xd0, yd0, zd1);
    final c101 = noise.getNoise3(xd1, yd0, zd1);
    final c011 = noise.getNoise3(xd0, yd1, zd1);
    final c111 = noise.getNoise3(xd1, yd1, zd1);

    final fx = lx * 0.25;
    final fy = ly * 0.25;
    final fz = lz * 0.25;
    final nx00 = c000 + (c100 - c000) * fx;
    final nx10 = c010 + (c110 - c010) * fx;
    final nx01 = c001 + (c101 - c001) * fx;
    final nx11 = c011 + (c111 - c011) * fx;
    final nxy0 = nx00 + (nx10 - nx00) * fy;
    final nxy1 = nx01 + (nx11 - nx01) * fy;
    return nxy0 + (nxy1 - nxy0) * fz;
  }

  /// True where the block at ([wx], [wy], [wz]), under a surface at [surface]
  /// (the first air cell of the column), is carved away.
  bool carved(int wx, int wy, int wz, int surface) {
    final depth = surface - wy;
    final c = _sampleTrilinear(cave, wx, wy, wz, 1.5);
    if (c > caveThreshold && depth > minDepth) return true;
    if (wy < cavernBelowY && depth > cavernMinDepth && _sampleTrilinear(cavern, wx, wy, wz, 2.0) > cavernThreshold) {
      return true;
    }
    return c > mouthThreshold && depth <= minDepth && surface > seaLevel + mouthAboveSea;
  }

  /// Allocates a reusable chunk-level `4 × 4 × 4` lattice sampler bound to this carver.
  CaveChunkGrid createChunkGrid() => CaveChunkGrid._(this);
}

/// Zero-allocation chunk-local `4 × 4 × 4` lattice cache matching [CaveCarver.carved]
/// bit-for-bit at every voxel while reducing 3D simplex calls by ~20×.
final class CaveChunkGrid {
  CaveChunkGrid._(this._carver)
    : _caveGrid = Float64List(_sliceStride * _maxGridY),
      _cavernGrid = Float64List(_sliceStride * ((math.max(0, _carver.cavernBelowY - 1) >> 2) + 2));

  static const int _gridXZ = 5; // x, z = 0, 4, 8, 12, 16
  static const int _sliceStride = _gridXZ * _gridXZ; // 25
  static const int _maxGridY = (ChunkSize.sizeY >> 2) + 2; // 34

  final CaveCarver _carver;
  final Float64List _caveGrid;
  final Float64List _cavernGrid;

  /// Pre-samples lattice corners for chunk origin `([ox], [oz])` up to [maxSurfaceY].
  void fillChunk(int ox, int oz, int maxSurfaceY) {
    final maxY = math.min(ChunkSize.sizeY - 1, maxSurfaceY - 1);
    if (maxY < 0) return;
    final maxGy = (maxY >> 2) + 1;
    final caveNoise = _carver.cave;
    for (var gy = 0; gy <= maxGy; gy++) {
      final wy = (gy << 2) * 1.5;
      final rowBase = gy * _sliceStride;
      for (var gz = 0; gz < _gridXZ; gz++) {
        final wz = (oz + (gz << 2)).toDouble();
        final zBase = rowBase + gz * _gridXZ;
        for (var gx = 0; gx < _gridXZ; gx++) {
          _caveGrid[zBase + gx] = caveNoise.getNoise3((ox + (gx << 2)).toDouble(), wy, wz);
        }
      }
    }

    final maxCavernY = math.min(maxY, _carver.cavernBelowY - 1);
    if (maxCavernY >= 0) {
      final maxCavGy = (maxCavernY >> 2) + 1;
      final cavernNoise = _carver.cavern;
      for (var gy = 0; gy <= maxCavGy; gy++) {
        final wy = (gy << 2) * 2.0;
        final rowBase = gy * _sliceStride;
        for (var gz = 0; gz < _gridXZ; gz++) {
          final wz = (oz + (gz << 2)).toDouble();
          final zBase = rowBase + gz * _gridXZ;
          for (var gx = 0; gx < _gridXZ; gx++) {
            _cavernGrid[zBase + gx] = cavernNoise.getNoise3((ox + (gx << 2)).toDouble(), wy, wz);
          }
        }
      }
    }
  }

  static double _interp(Float64List grid, int gx, int gy, int gz, int lx, int y, int lz) {
    final base = gy * _sliceStride + gz * _gridXZ + gx;
    final fx = (lx & 3) * 0.25;
    final fy = (y & 3) * 0.25;
    final fz = (lz & 3) * 0.25;
    if (fx == 0.0 && fy == 0.0 && fz == 0.0) return grid[base];

    final c000 = grid[base];
    final c100 = grid[base + 1];
    final c010 = grid[base + _sliceStride];
    final c110 = grid[base + _sliceStride + 1];
    final c001 = grid[base + _gridXZ];
    final c101 = grid[base + _gridXZ + 1];
    final c011 = grid[base + _sliceStride + _gridXZ];
    final c111 = grid[base + _sliceStride + _gridXZ + 1];

    final nx00 = c000 + (c100 - c000) * fx;
    final nx10 = c010 + (c110 - c010) * fx;
    final nx01 = c001 + (c101 - c001) * fx;
    final nx11 = c011 + (c111 - c011) * fx;
    final nxy0 = nx00 + (nx10 - nx00) * fy;
    final nxy1 = nx01 + (nx11 - nx01) * fy;
    return nxy0 + (nxy1 - nxy0) * fz;
  }

  /// Evaluates cave carving at chunk-local `([lx], [y], [lz])` (`0..15`).
  bool carvedLocal(int lx, int y, int lz, int surface) {
    final depth = surface - y;
    final gx = lx >> 2;
    final gy = y >> 2;
    final gz = lz >> 2;
    final c = _interp(_caveGrid, gx, gy, gz, lx, y, lz);
    if (c > _carver.caveThreshold && depth > _carver.minDepth) return true;
    if (y < _carver.cavernBelowY &&
        depth > _carver.cavernMinDepth &&
        _interp(_cavernGrid, gx, gy, gz, lx, y, lz) > _carver.cavernThreshold) {
      return true;
    }
    return c > _carver.mouthThreshold &&
        depth <= _carver.minDepth &&
        surface > _carver.seaLevel + _carver.mouthAboveSea;
  }
}
