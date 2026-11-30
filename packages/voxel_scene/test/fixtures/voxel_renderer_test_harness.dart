import 'dart:async';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_scene/gpu.dart' as gpu;
import 'package:flutter_scene/scene.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/worker.dart';
import 'package:voxel_scene/board.dart';

class TestParameters extends Fake implements MaterialParameters {
  final floats = <String, double>{};
  @override
  void setFloat(String name, double value) {
    floats[name] = value;
  }

  @override
  double getFloat(String name) => floats[name] ?? 0;

  @override
  void setColor(String name, Color value) {}
}

class TestMaterial extends Fake implements PreprocessedMaterial {
  @override
  final TestParameters parameters = TestParameters();
}

/// Exercises custom projection wrappers without importing a scene UI type.
class WrappedProjection extends CameraProjection {
  WrappedProjection(this.lens);
  CameraProjection lens;

  @override
  vm.Matrix4 getProjectionMatrix(double aspectRatio, {vm.Vector2? jitter}) =>
      lens.getProjectionMatrix(aspectRatio, jitter: jitter);
}

class TestWorker extends Fake implements VoxelWorker {
  final jobs = <VoxelMeshJob>[];
  final pending = <Completer<List<VoxelMeshPart>>>[];
  @override
  Map<String, Object> get measurementStats => const {};
  @override
  Future<List<VoxelMeshPart>> mesh(VoxelMeshJob job) {
    jobs.add(job);
    final completer = Completer<List<VoxelMeshPart>>();
    pending.add(completer);
    return completer.future;
  }

  int disposed = 0;
  @override
  void dispose() {
    disposed++;
  }
}

class TestGeometry extends Geometry {
  TestGeometry(this.radius, this.kind);
  double radius;
  bool inShadowPass = false;
  final VoxelMeshKind kind;
  MeshDrawSelection selector(MeshDrawContext context) => VoxelGeometry.selectRoundedDraw(
    context.pass,
    radius: radius,
    onShadowPass: (inShadow) => inShadowPass = inShadow,
  );
  @override
  void bind(
    dynamic pass,
    TransientWriter transientsBuffer,
    vm.Matrix4 modelTransform,
    vm.Matrix4 cameraTransform,
    vm.Vector3 cameraPosition, {
    gpu.Shader? shaderOverride,
    double depthBias = 0,
  }) {}
}

class TestGeometryFactory extends Fake implements VoxelGeometry {
  final created = <TestGeometry>[];
  final released = <TestGeometry>[];
  int framesAdvanced = 0;
  int trimCalls = 0;
  int createMicros = 3000;
  @override
  Geometry create(VoxelMeshPart part, {double radius = 0}) {
    final result = TestGeometry(radius, part.kind);
    created.add(result);
    // Force the upload budget to yield after one part, without GPU work.
    final watch = Stopwatch()..start();
    while (watch.elapsedMicroseconds < createMicros) {}
    return result;
  }

  @override
  void setCornerRadius(Geometry geometry, double radius) {
    (geometry as TestGeometry).radius = radius;
  }

  @override
  MeshDrawSelector? drawSelectorFor(Geometry geometry) {
    final g = geometry as TestGeometry;
    return g.kind == VoxelMeshKind.roundedCubes ? g.selector : null;
  }

  @override
  void advanceFrame() {
    framesAdvanced++;
  }

  @override
  void releaseGeometry(Geometry geometry) {
    released.add(geometry as TestGeometry);
  }

  @override
  void releaseNode(Node node) {
    for (final child in node.children) {
      final mesh = child.mesh;
      if (mesh == null) continue;
      for (final p in mesh.primitives) {
        releaseGeometry(p.geometry);
      }
    }
  }

  @override
  void trimBufferPool({int maxBytes = 4 * 1024 * 1024}) {
    trimCalls++;
  }
}

VoxelMeshPart testMeshPart(VoxelMeshKind kind) => VoxelMeshPart(
  Uint32List.fromList([VoxelMeshRecord.packRoundedWord0(0, 0, 0, 1, 1), VoxelMeshRecord.packRoundedWord1(0xFF0000, 1)]),
  kind: kind,
);

/// Exercises memory policy without allocating large arrays or GPU buffers.
class SizedPart extends VoxelMeshPart {
  SizedPart(this.gpuBytes) : super(Uint32List(2));
  @override
  final int gpuBytes;
}
