import 'dart:convert';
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

    final bundleAscii = latin1.decode(terrainBundle.readAsBytesSync());
    expect(bundleAscii, contains('TerrainVertex'));
    expect(bundleAscii, contains('TerrainDepthVertex'));
    expect(bundleAscii, contains('TerrainFragment'));
    expect(bundleAscii, contains('TerrainCubeFragment'));

    final terrainVert = File('shaders/terrain_instanced.vert').readAsStringSync();
    expect(terrainVert, contains('in uint corner_code;'));
    expect(terrainVert, contains('in uvec3 quad_record;'));
    expect(terrainVert, isNot(contains('TerrainInfo')), reason: 'TerrainInfo belongs in fragment shader');

    final terrainDepthVert = File('shaders/terrain_instanced_depth.vert').readAsStringSync();
    expect(terrainDepthVert, contains('in uint corner_code;'));
    expect(terrainDepthVert, contains('in uvec3 quad_record;'));
    expect(terrainDepthVert, contains('ApplyDepthBias('));
    // Verify depth-only shader truly drops color, AO, normal transform, and light unpacking.
    expect(terrainDepthVert, isNot(contains('quad_record.z')));
    expect(terrainDepthVert, isNot(contains('kAoFactors')));
    expect(terrainDepthVert, isNot(contains('kFaceTints')));
    expect(terrainDepthVert, isNot(contains('mat3(voxel.model_transform)')));
    expect(terrainDepthVert, contains('v_normal = vec3(0.0);'));
    expect(terrainDepthVert, contains('v_color = vec4(0.0);'));

    final terrainFrag = File('shaders/terrain.frag').readAsStringSync();
    expect(terrainFrag, contains('GetUV0().x > 0.5 ? 1.0 : VoxelTint()'));
    expect(terrainFrag, contains('TerrainLight(GetUV1())'));

    final voxelBundleAscii = latin1.decode(voxelBundle.readAsBytesSync());
    expect(voxelBundleAscii, contains('VoxelFaces'));
    expect(voxelBundleAscii, contains('VoxelRounded'));

    final voxelVert = File('shaders/voxel_faces.vert').readAsStringSync();
    expect(voxelVert, contains('in vec3 face_record;'));
    expect(voxelVert, contains('floor((position + 1.0) * 0.5)'));
    expect(voxelVert, isNot(contains('parity')));
    expect(voxelVert, isNot(contains('pitch')));
  });
}
