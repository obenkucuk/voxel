import 'dart:ui' as ui;

import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/voxel_engine.dart';
import 'package:voxel_scene/voxel_scene.dart';

void main() {
  test('MirroredCamera negates X in projection and SelectionOutline builds 12 edges', () {
    final cam = MirroredCamera(
      position: Vector3(0, 10, 10),
      target: Vector3.zero(),
    );
    final proj = cam.projection.getProjectionMatrix(16 / 9);
    final baseProj = PerspectiveProjection(
      fovRadiansY: cam.fovRadiansY,
      near: cam.fovNear,
      far: cam.fovFar,
    ).getProjectionMatrix(16 / 9);
    expect(proj.getRow(0), equals(-baseProj.getRow(0)));

    final outline = SelectionOutline();
    expect(outline.visible, isFalse);
    expect(outline.node.shadowCastingMode, ShadowCastingMode.off);
    final sticks = SelectionOutline.stickBoxes(const CollisionBox(0, 0, 0, 1, 1, 1));
    expect(sticks.length, 12);

    final arrays = BoxMesh.arrays(sticks);
    expect(arrays.positions.length, 12 * 24 * 3);
    expect(arrays.normals.length, 12 * 24 * 3);
    expect(arrays.indices.length, 12 * 36);

    final prim = MirroredCamera.primitiveNode(
      Mesh.primitives(primitives: const []),
      castsShadows: false,
    );
    expect(prim.shadowCastingMode, ShadowCastingMode.off);
  });

  test('ScenePacer paces picture recording and VoxelBoxModel/VoxelModelMesh/RigPart pose cleanly', () {
    final pacer = ScenePacer();
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    var renders = 0;

    pacer.paint(canvas, completed: 0, render: (_) => ++renders);
    expect(pacer.inFlight, isTrue);
    expect(pacer.showing, isNull);
    expect(renders, 1);

    // While submission 1 is not yet completed, a second Flutter paint must not start a new GPU render.
    pacer.paint(canvas, completed: 0, render: (_) => ++renders);
    expect(renders, 1);

    // Once completed reaches 1, showing swaps and the next render records.
    pacer.paint(canvas, completed: 1, render: (_) => ++renders);
    expect(pacer.showing, isNotNull);
    expect(renders, 2);

    pacer.dispose();
    recorder.endRecording().dispose();

    final node = Node();
    final rig = RigPart(node, Vector3(1, 2, 3))
      ..rx = 0.2
      ..ry = 0.5
      ..offY = 0.25
      ..apply();
    expect(rig.node.localTransform.getTranslation().y, closeTo(2.25, 1e-6));

    final voxels = <IVec3, Vector3>{const IVec3(0, 0, 0): Vector3(1, 0, 0)};
    final arrays = VoxelBoxModel.arrays(voxels, 1.0)!;
    expect(arrays.faces, 6);
    expect(VoxelModelMesh.tinted(Vector4(1, 0.5, 0.25, 1)), same(VoxelModelMesh.tinted(Vector4(1, 0.5, 0.25, 1))));
    expect(VoxelModelMesh.flash(), isNotNull);
  });
}
