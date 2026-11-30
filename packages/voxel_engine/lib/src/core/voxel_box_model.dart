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

  /// Builds flat culled vertex arrays for [voxels] scaled by [scale] around [origin].
  /// Returns `null` when [voxels] is empty.
  static VoxelModelArrays? arrays(Map<IVec3, Vector3> voxels, double scale, [Vector3? origin]) {
    final o = origin ?? Vector3.zero();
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
