import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('compiled terrain and voxel shader bundles exist and preserve contracts', () {
    final terrainBundle = File('assets/shaders/terrain.shaderbundle');
    final voxelBundle = File('assets/shaders/voxel.shaderbundle');
    expect(terrainBundle.existsSync(), isTrue);
    expect(terrainBundle.lengthSync(), greaterThan(100000));
    expect(voxelBundle.existsSync(), isTrue);
    expect(voxelBundle.lengthSync(), greaterThan(20000));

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
    expect(voxelBundleAscii, contains('VoxelFacesDepth'));
    expect(voxelBundleAscii, contains('VoxelRounded'));
    expect(voxelBundleAscii, contains('VoxelRoundedDepth'));

    final voxelVert = File('shaders/voxel_faces.vert').readAsStringSync();
    expect(voxelVert, contains('in uint corner_code;'));
    expect(voxelVert, contains('in uvec2 face_record;'));
    expect(voxelVert, contains('floor((position + 1.0) * 0.5)'));
    expect(voxelVert, contains('ApplyDepthBias('));
    expect(voxelVert, contains('float depth_bias;'));
    expect(voxelVert, isNot(contains('parity')));
    expect(voxelVert, isNot(contains('pitch')));

    final voxelRoundedVert = File('shaders/voxel_rounded.vert').readAsStringSync();
    expect(voxelRoundedVert, contains('in uvec2 face_record;'));
    expect(voxelRoundedVert, contains('ApplyDepthBias('));
    expect(voxelRoundedVert, contains('float depth_bias;'));

    for (final path in ['shaders/voxel_faces_depth.vert', 'shaders/voxel_rounded_depth.vert']) {
      final source = File(path).readAsStringSync();
      expect(source, contains('in uvec2 face_record;'), reason: path);
      expect(source, contains('ApplyDepthBias('), reason: path);
      expect(source, contains('v_normal = vec3(0.0);'), reason: path);
      expect(source, contains('v_color = vec4(0.0);'), reason: path);
      expect(source, isNot(contains('pow(')), reason: path);
      expect(source, isNot(contains('0xFFFFFFu')), reason: path);
      expect(source, isNot(contains('face_record.z')), reason: path);
    }

    final voxelRoundedDepthVert = File('shaders/voxel_rounded_depth.vert').readAsStringSync();
    expect(voxelRoundedDepthVert, contains('float radius = voxel.shape.x;'));
  });
}
