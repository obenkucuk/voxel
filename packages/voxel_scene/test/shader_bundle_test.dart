import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('compiled terrain and voxel shader bundles exist and shaders preserve uvec3 contract', () {
    final terrainBundle = File('assets/shaders/terrain.shaderbundle');
    final voxelBundle = File('assets/shaders/voxel.shaderbundle');
    expect(terrainBundle.existsSync(), isTrue);
    expect(terrainBundle.lengthSync(), greaterThan(100000));
    expect(voxelBundle.existsSync(), isTrue);
    expect(voxelBundle.lengthSync(), greaterThan(10000));

    final terrainVert = File('shaders/terrain_instanced.vert').readAsStringSync();
    expect(terrainVert, contains('in uint corner_code;'));
    expect(terrainVert, contains('in uvec3 quad_record;'));
    expect(terrainVert, isNot(contains('TerrainInfo')), reason: 'TerrainInfo belongs in fragment shader');

    final terrainFrag = File('shaders/terrain.frag').readAsStringSync();
    expect(terrainFrag, contains('GetUV0().x > 0.5 ? 1.0 : VoxelTint()'));
    expect(terrainFrag, contains('TerrainLight(GetUV1())'));

    final voxelVert = File('shaders/voxel_faces_candidate.vert').readAsStringSync();
    expect(voxelVert, contains('uint strip_axis = (extents >> 9u) & 3u;'));
  });
}
