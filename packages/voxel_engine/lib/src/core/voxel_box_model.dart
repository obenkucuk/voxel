import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart';

import 'ivec3.dart';

/// Minimal interface for a sparse box-voxel model meshed into scene geometry
/// without coupling `voxel_scene` to gameplay item types.
abstract interface class VoxelBoxMeshSource {
  /// Sparse `(x, y, z)` cells mapped to linear RGB colors.
  Map<IVec3, Vector3> get voxels;

  /// Side length of each voxel cell in metres.
  double get scale;

  /// Model-space origin subtracted before scaling.
  Vector3 get origin;
}

/// Builder and mesher for small dynamic/entity voxel models (creatures, items,
/// drops) represented as sparse `(IVec3 -> linear RGB)` maps.
abstract final class VoxelBoxModel {
  static const List<int> _faceVerts = [
    0, 1, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, // +Y
    0, 0, 0, 0, 0, 1, 1, 0, 1, 1, 0, 0, // -Y
    1, 0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, // +X
    0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, // -X
    0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, 1, // +Z
    0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, // -Z
  ];

  static const List<IVec3> _faceNormals = [
    IVec3(0, 1, 0),
    IVec3(0, -1, 0),
    IVec3(1, 0, 0),
    IVec3(-1, 0, 0),
    IVec3(0, 0, 1),
    IVec3(0, 0, -1),
  ];

  /// Directional face shading multipliers in face order `+Y, -Y, +X, -X, +Z, -Z`.
  static const List<double> faceTint = [1.0, 0.6, 0.84, 0.84, 0.74, 0.74];

  /// Fills inclusive cell box [from]..[to] in [voxels] with [color] jittered
  /// deterministically by up to `±jitter`.
  static void box(Map<IVec3, Vector3> voxels, IVec3 from, IVec3 to, Vector3 color, [double jitter = 0.05]) {
    for (var x = from.x; x <= to.x; x++) {
      for (var y = from.y; y <= to.y; y++) {
        for (var z = from.z; z <= to.z; z++) {
          final h = (x * 73856093) ^ (y * 19349663) ^ (z * 83492791);
          final n = 1.0 + ((h.abs() % 1000) / 1000.0 - 0.5) * 2.0 * jitter;
          voxels[IVec3(x, y, z)] = Vector3(color.x * n, color.y * n, color.z * n);
        }
      }
    }
  }

  /// Mirrors [voxels] across `x = 0` without reversing triangle winding.
  static Map<IVec3, Vector3> mirrorX(Map<IVec3, Vector3> voxels) => {
    for (final e in voxels.entries) IVec3(-e.key.x - 1, e.key.y, e.key.z): e.value,
  };

  /// Builds flat greedy-merged culled vertex arrays for [voxels] scaled by
  /// [scale] around [origin]. Adjacent coplanar exposed faces of identical
  /// RGB color are merged into maximal rectangles; very sparse bounds fall back
  /// to unmerged per-cell culling. Returns `null` when [voxels] is empty.
  static VoxelModelArrays? arrays(Map<IVec3, Vector3> voxels, double scale, [Vector3? origin]) {
    if (voxels.isEmpty) return null;
    final o = origin ?? Vector3.zero();

    var minX = 0, maxX = 0, minY = 0, maxY = 0, minZ = 0, maxZ = 0;
    var firstKey = true;
    for (final p in voxels.keys) {
      if (firstKey) {
        minX = maxX = p.x;
        minY = maxY = p.y;
        minZ = maxZ = p.z;
        firstKey = false;
      } else {
        if (p.x < minX) minX = p.x;
        if (p.x > maxX) maxX = p.x;
        if (p.y < minY) minY = p.y;
        if (p.y > maxY) maxY = p.y;
        if (p.z < minZ) minZ = p.z;
        if (p.z > maxZ) maxZ = p.z;
      }
    }

    final nx = maxX - minX + 1;
    final ny = maxY - minY + 1;
    final nz = maxZ - minZ + 1;
    final px = nx + 2;
    final py = ny + 2;
    final pz = nz + 2;
    const maxDenseVolume = 300000;
    if (nx > maxDenseVolume ||
        ny > maxDenseVolume ||
        nz > maxDenseVolume ||
        px * py > maxDenseVolume ||
        px * py * pz > maxDenseVolume) {
      return _arraysSparse(voxels, scale, o);
    }

    final strideZ = px;
    final strideY = px * pz;
    final grid = Int32List(py * strideY);
    final colorIds = <(double, double, double), int>{};
    var paletteRgb = Float64List(64 * 3);
    var nextColorId = 1;

    for (final e in voxels.entries) {
      final p = e.key;
      final c = e.value;
      final key = (c.x, c.y, c.z);
      var id = colorIds[key];
      if (id == null) {
        id = nextColorId++;
        colorIds[key] = id;
        final off = (id - 1) * 3;
        if (off + 3 > paletteRgb.length) {
          final grown = Float64List(paletteRgb.length * 2)..setRange(0, paletteRgb.length, paletteRgb);
          paletteRgb = grown;
        }
        paletteRgb[off] = c.x;
        paletteRgb[off + 1] = c.y;
        paletteRgb[off + 2] = c.z;
      }
      grid[(p.y - minY + 1) * strideY + (p.z - minZ + 1) * strideZ + (p.x - minX + 1)] = id;
    }

    final maxMask = math.max(nx * nz, math.max(nz * ny, ny * nx));
    final mask = Int32List(maxMask);
    var quadBuf = Int32List(256 * 7);
    var faces = 0;
    final baseGrid = strideY + strideZ + 1;

    for (var f = 0; f < 6; f++) {
      final int np, nu, nv, sp, su, sv, minP, minU, minV;
      switch (f >> 1) {
        case 0: // +Y, -Y: plane=Y, u=X, v=Z
          np = ny;
          nu = nx;
          nv = nz;
          sp = strideY;
          su = 1;
          sv = strideZ;
          minP = minY;
          minU = minX;
          minV = minZ;
        case 1: // +X, -X: plane=X, u=Z, v=Y
          np = nx;
          nu = nz;
          nv = ny;
          sp = 1;
          su = strideZ;
          sv = strideY;
          minP = minX;
          minU = minZ;
          minV = minY;
        default: // +Z, -Z: plane=Z, u=Y, v=X
          np = nz;
          nu = ny;
          nv = nx;
          sp = strideZ;
          su = strideY;
          sv = 1;
          minP = minZ;
          minU = minY;
          minV = minX;
      }
      final isPositive = (f & 1) == 0;
      final neighborDelta = isPositive ? sp : -sp;
      final planeBias = isPositive ? 1 : 0;

      for (var p = 0; p < np; p++) {
        final sliceBase = baseGrid + p * sp;
        var any = false;
        for (var v = 0; v < nv; v++) {
          var cell = sliceBase + v * sv;
          final row = v * nu;
          for (var u = 0; u < nu; u++, cell += su) {
            final id = grid[cell];
            if (id != 0 && grid[cell + neighborDelta] == 0) {
              mask[row + u] = id;
              any = true;
            } else {
              mask[row + u] = 0;
            }
          }
        }
        if (!any) continue;

        final planeCoord = minP + p + planeBias;
        for (var v = 0; v < nv; v++) {
          final row = v * nu;
          var u = 0;
          while (u < nu) {
            final id = mask[row + u];
            if (id == 0) {
              u++;
              continue;
            }
            var du = 1;
            while (u + du < nu && mask[row + u + du] == id) {
              du++;
            }
            var dv = 1;
            height:
            while (v + dv < nv) {
              final nextRow = (v + dv) * nu + u;
              for (var k = 0; k < du; k++) {
                if (mask[nextRow + k] != id) break height;
              }
              dv++;
            }
            for (var dvIdx = 0; dvIdx < dv; dvIdx++) {
              final clearStart = (v + dvIdx) * nu + u;
              mask.fillRange(clearStart, clearStart + du, 0);
            }
            final qOff = faces * 7;
            if (qOff + 7 > quadBuf.length) {
              final grown = Int32List(quadBuf.length * 2)..setRange(0, quadBuf.length, quadBuf);
              quadBuf = grown;
            }
            quadBuf[qOff] = f;
            quadBuf[qOff + 1] = planeCoord;
            quadBuf[qOff + 2] = minU + u;
            quadBuf[qOff + 3] = minV + v;
            quadBuf[qOff + 4] = du;
            quadBuf[qOff + 5] = dv;
            quadBuf[qOff + 6] = id;
            faces++;
            u += du;
          }
        }
      }
    }

    if (faces == 0) return null;
    final positions = Float32List(faces * 12);
    final normals = Float32List(faces * 12);
    final colors = Float32List(faces * 16);
    final indices = Int32List(faces * 6);
    var vIdx = 0;
    var iIdx = 0;
    final ox = o.x;
    final oy = o.y;
    final oz = o.z;

    for (var q = 0; q < faces; q++) {
      final qOff = q * 7;
      final f = quadBuf[qOff];
      final planeCoord = quadBuf[qOff + 1];
      final uStart = quadBuf[qOff + 2];
      final vStart = quadBuf[qOff + 3];
      final du = quadBuf[qOff + 4];
      final dv = quadBuf[qOff + 5];
      final colorOff = (quadBuf[qOff + 6] - 1) * 3;

      final tint = faceTint[f];
      final n = _faceNormals[f];
      final nxf = n.x.toDouble();
      final nyf = n.y.toDouble();
      final nzf = n.z.toDouble();
      final cr = paletteRgb[colorOff] * tint;
      final cg = paletteRgb[colorOff + 1] * tint;
      final cb = paletteRgb[colorOff + 2] * tint;
      final isPositive = (f & 1) == 0;
      final first = vIdx;

      switch (f >> 1) {
        case 0: // Y plane, u=X, v=Z
          final pyf = (planeCoord - oy) * scale;
          final u0 = (uStart - ox) * scale;
          final u1 = (uStart + du - ox) * scale;
          final v0 = (vStart - oz) * scale;
          final v1 = (vStart + dv - oz) * scale;
          final pOff = vIdx * 3;
          positions[pOff] = u0;
          positions[pOff + 1] = pyf;
          positions[pOff + 2] = v0;
          positions[pOff + 3] = isPositive ? u1 : u0;
          positions[pOff + 4] = pyf;
          positions[pOff + 5] = isPositive ? v0 : v1;
          positions[pOff + 6] = u1;
          positions[pOff + 7] = pyf;
          positions[pOff + 8] = v1;
          positions[pOff + 9] = isPositive ? u0 : u1;
          positions[pOff + 10] = pyf;
          positions[pOff + 11] = isPositive ? v1 : v0;
        case 1: // X plane, u=Z, v=Y
          final pxf = (planeCoord - ox) * scale;
          final u0 = (uStart - oz) * scale;
          final u1 = (uStart + du - oz) * scale;
          final v0 = (vStart - oy) * scale;
          final v1 = (vStart + dv - oy) * scale;
          final pOff = vIdx * 3;
          positions[pOff] = pxf;
          positions[pOff + 1] = v0;
          positions[pOff + 2] = u0;
          positions[pOff + 3] = pxf;
          positions[pOff + 4] = isPositive ? v0 : v1;
          positions[pOff + 5] = isPositive ? u1 : u0;
          positions[pOff + 6] = pxf;
          positions[pOff + 7] = v1;
          positions[pOff + 8] = u1;
          positions[pOff + 9] = pxf;
          positions[pOff + 10] = isPositive ? v1 : v0;
          positions[pOff + 11] = isPositive ? u0 : u1;
        default: // Z plane, u=Y, v=X
          final pzf = (planeCoord - oz) * scale;
          final u0 = (uStart - oy) * scale;
          final u1 = (uStart + du - oy) * scale;
          final v0 = (vStart - ox) * scale;
          final v1 = (vStart + dv - ox) * scale;
          final pOff = vIdx * 3;
          positions[pOff] = v0;
          positions[pOff + 1] = u0;
          positions[pOff + 2] = pzf;
          positions[pOff + 3] = isPositive ? v0 : v1;
          positions[pOff + 4] = isPositive ? u1 : u0;
          positions[pOff + 5] = pzf;
          positions[pOff + 6] = v1;
          positions[pOff + 7] = u1;
          positions[pOff + 8] = pzf;
          positions[pOff + 9] = isPositive ? v1 : v0;
          positions[pOff + 10] = isPositive ? u0 : u1;
          positions[pOff + 11] = pzf;
      }

      for (var i = 0; i < 4; i++) {
        final nOff = vIdx * 3;
        normals[nOff] = nxf;
        normals[nOff + 1] = nyf;
        normals[nOff + 2] = nzf;
        final cOff = vIdx * 4;
        colors[cOff] = cr;
        colors[cOff + 1] = cg;
        colors[cOff + 2] = cb;
        colors[cOff + 3] = 1.0;
        vIdx++;
      }
      indices[iIdx++] = first;
      indices[iIdx++] = first + 1;
      indices[iIdx++] = first + 2;
      indices[iIdx++] = first;
      indices[iIdx++] = first + 2;
      indices[iIdx++] = first + 3;
    }

    return VoxelModelArrays(faces, positions, normals, colors, indices);
  }

  static VoxelModelArrays? _arraysSparse(Map<IVec3, Vector3> voxels, double scale, Vector3 o) {
    var faces = 0;
    for (final p in voxels.keys) {
      for (var f = 0; f < 6; f++) {
        if (!voxels.containsKey(p + _faceNormals[f])) faces++;
      }
    }
    if (faces == 0) return null;
    final positions = Float32List(faces * 12);
    final normals = Float32List(faces * 12);
    final colors = Float32List(faces * 16);
    final indices = Int32List(faces * 6);
    var v = 0;
    var ii = 0;
    for (final e in voxels.entries) {
      final p = e.key;
      final color = e.value;
      for (var f = 0; f < 6; f++) {
        if (voxels.containsKey(p + _faceNormals[f])) continue;
        final tint = faceTint[f];
        final n = _faceNormals[f];
        final first = v;
        for (var i = 0; i < 4; i++) {
          final k = f * 12 + i * 3;
          positions[v * 3] = (p.x + _faceVerts[k] - o.x) * scale;
          positions[v * 3 + 1] = (p.y + _faceVerts[k + 1] - o.y) * scale;
          positions[v * 3 + 2] = (p.z + _faceVerts[k + 2] - o.z) * scale;
          normals[v * 3] = n.x.toDouble();
          normals[v * 3 + 1] = n.y.toDouble();
          normals[v * 3 + 2] = n.z.toDouble();
          colors[v * 4] = color.x * tint;
          colors[v * 4 + 1] = color.y * tint;
          colors[v * 4 + 2] = color.z * tint;
          colors[v * 4 + 3] = 1.0;
          v++;
        }
        indices[ii++] = first;
        indices[ii++] = first + 1;
        indices[ii++] = first + 2;
        indices[ii++] = first;
        indices[ii++] = first + 2;
        indices[ii++] = first + 3;
      }
    }
    return VoxelModelArrays(faces, positions, normals, colors, indices);
  }
}

/// Flat mesh buffers emitted by [VoxelBoxModel.arrays].
class VoxelModelArrays {
  /// Creates flat mesh buffers from [faces] quads and their vertex/index arrays.
  const VoxelModelArrays(this.faces, this.positions, this.normals, this.colors, this.indices);

  /// Number of emitted quad faces.
  final int faces;

  /// Interleaved `x, y, z` vertex positions (`faces * 12` floats).
  final Float32List positions;

  /// Interleaved `nx, ny, nz` vertex normals (`faces * 12` floats).
  final Float32List normals;

  /// Interleaved linear `r, g, b, a` vertex colors (`faces * 16` floats).
  final Float32List colors;

  /// Triangle vertex indices (`faces * 6` integers).
  final Int32List indices;
}
