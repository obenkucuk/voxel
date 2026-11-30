import 'dart:collection';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';

const List<int> _refFaceVerts = [
  0, 1, 0, 1, 1, 0, 1, 1, 1, 0, 1, 1, // +Y
  0, 0, 0, 0, 0, 1, 1, 0, 1, 1, 0, 0, // -Y
  1, 0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, // +X
  0, 0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, // -X
  0, 0, 1, 0, 1, 1, 1, 1, 1, 1, 0, 1, // +Z
  0, 0, 0, 1, 0, 0, 1, 1, 0, 0, 1, 0, // -Z
];

const List<IVec3> _refFaceNormals = [
  IVec3(0, 1, 0),
  IVec3(0, -1, 0),
  IVec3(1, 0, 0),
  IVec3(-1, 0, 0),
  IVec3(0, 0, 1),
  IVec3(0, 0, -1),
];

VoxelModelArrays _bruteForceArrays(Map<IVec3, Vector3> voxels, double scale, Vector3 origin) {
  var faces = 0;
  for (final p in voxels.keys) {
    for (var f = 0; f < 6; f++) {
      if (!voxels.containsKey(p + _refFaceNormals[f])) faces++;
    }
  }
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
      if (voxels.containsKey(p + _refFaceNormals[f])) continue;
      final tint = VoxelBoxModel.faceTint[f];
      final n = _refFaceNormals[f];
      final first = v;
      for (var i = 0; i < 4; i++) {
        final k = f * 12 + i * 3;
        positions[v * 3] = (p.x + _refFaceVerts[k] - origin.x) * scale;
        positions[v * 3 + 1] = (p.y + _refFaceVerts[k + 1] - origin.y) * scale;
        positions[v * 3 + 2] = (p.z + _refFaceVerts[k + 2] - origin.z) * scale;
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

typedef _BucketKey = (int nx, int ny, int nz, double r, double g, double b);

Map<_BucketKey, double> _areaByNormalAndColor(VoxelModelArrays arrays) {
  final areas = HashMap<_BucketKey, double>();
  for (var q = 0; q < arrays.faces; q++) {
    final pBase = q * 12;
    final cBase = q * 16;
    final p0 = Vector3(arrays.positions[pBase], arrays.positions[pBase + 1], arrays.positions[pBase + 2]);
    final p1 = Vector3(arrays.positions[pBase + 3], arrays.positions[pBase + 4], arrays.positions[pBase + 5]);
    final p2 = Vector3(arrays.positions[pBase + 6], arrays.positions[pBase + 7], arrays.positions[pBase + 8]);
    final p3 = Vector3(arrays.positions[pBase + 9], arrays.positions[pBase + 10], arrays.positions[pBase + 11]);
    final n = Vector3(arrays.normals[pBase], arrays.normals[pBase + 1], arrays.normals[pBase + 2]);

    // Check mirrored-camera winding (matches chunk mesh winding).
    final cross = (p1 - p0).cross(p2 - p0);
    expect(cross.dot(n), lessThan(0.0));
    final tri2 = (p2 - p0).cross(p3 - p0);
    expect(tri2.dot(n), lessThan(0.0));
    final area = 0.5 * (cross.length + tri2.length);

    final key = (
      n.x.round(),
      n.y.round(),
      n.z.round(),
      arrays.colors[cBase],
      arrays.colors[cBase + 1],
      arrays.colors[cBase + 2],
    );
    areas[key] = (areas[key] ?? 0.0) + area;
  }
  return areas;
}

(Vector3 min, Vector3 max) _bounds(VoxelModelArrays arrays) {
  var minX = arrays.positions[0], maxX = arrays.positions[0];
  var minY = arrays.positions[1], maxY = arrays.positions[1];
  var minZ = arrays.positions[2], maxZ = arrays.positions[2];
  for (var i = 0; i < arrays.positions.length; i += 3) {
    final x = arrays.positions[i], y = arrays.positions[i + 1], z = arrays.positions[i + 2];
    if (x < minX) minX = x;
    if (x > maxX) maxX = x;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
    if (z < minZ) minZ = z;
    if (z > maxZ) maxZ = z;
  }
  return (Vector3(minX, minY, minZ), Vector3(maxX, maxY, maxZ));
}

void main() {
  test('VoxelBoxModel.arrays returns null when empty and collapses 16x1x16 slab to 6 greedy faces', () {
    expect(VoxelBoxModel.arrays(const {}, 1.0), isNull);

    final slab = <IVec3, Vector3>{};
    VoxelBoxModel.box(slab, const IVec3(0, 0, 0), const IVec3(15, 0, 15), Vector3(0.4, 0.7, 0.2), 0.0);
    final arrays = VoxelBoxModel.arrays(slab, 0.25, Vector3(1, 2, 3))!;
    expect(arrays.faces, 6);
    expect(arrays.indices.length, 36);
  });

  test('VoxelBoxModel.arrays greedy output matches brute-force geometry for jitter=0.0 and jitter=0.05', () {
    for (final jitter in const [0.0, 0.05]) {
      final voxels = <IVec3, Vector3>{};
      // Asymmetric L-shaped + hollow multi-color model spanning negative & positive coords.
      VoxelBoxModel.box(voxels, const IVec3(-2, 0, -1), const IVec3(3, 3, 4), Vector3(0.8, 0.2, 0.1), jitter);
      VoxelBoxModel.box(voxels, const IVec3(4, 0, 2), const IVec3(7, 5, 4), Vector3(0.1, 0.6, 0.9), jitter);
      voxels.remove(const IVec3(0, 1, 1));
      voxels.remove(const IVec3(1, 1, 1));

      final origin = Vector3(0.5, -1.0, 2.0);
      const scale = 0.5;
      final actual = VoxelBoxModel.arrays(voxels, scale, origin)!;
      final expected = _bruteForceArrays(voxels, scale, origin);

      if (jitter == 0.0) {
        expect(actual.faces, lessThan(expected.faces));
      } else {
        expect(actual.faces, expected.faces);
      }
      expect(_bounds(actual), _bounds(expected));

      final actualAreas = _areaByNormalAndColor(actual);
      final expectedAreas = _areaByNormalAndColor(expected);
      expect(actualAreas.keys, unorderedEquals(expectedAreas.keys));
      for (final key in expectedAreas.keys) {
        expect(actualAreas[key]!, closeTo(expectedAreas[key]!, 1e-5));
      }
    }
  });

  test('VoxelBoxModel.arrays falls back to sparse culling when bounding volume exceeds dense limit', () {
    final sparse = <IVec3, Vector3>{
      const IVec3(0, 0, 0): Vector3(1.0, 0.0, 0.0),
      const IVec3(500, 0, 0): Vector3(0.0, 1.0, 0.0),
    };
    final arrays = VoxelBoxModel.arrays(sparse, 1.0)!;
    expect(arrays.faces, 12);
  });
}
