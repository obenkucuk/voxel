import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/spatial.dart';

void main() {
  test('VoxelFrustum retains visible and shadow-casting regions while culling behind-camera boxes', () {
    final view = vm.makeViewMatrix(vm.Vector3(0, 10, -20), vm.Vector3(0, 0, 0), vm.Vector3(0, 1, 0));
    final proj = vm.makePerspectiveMatrix(1.0, 16 / 9, 0.1, 100.0);
    final frustum = vm.Frustum()..setFromMatrix(proj.multiplied(view));
    final cull = VoxelFrustum(frustum, vm.Vector3(-0.3, -0.9, 0.2));

    expect(cull.sees(vm.Vector3(0, 0, 0), vm.Vector3.all(2)), isTrue);
    expect(cull.sees(vm.Vector3(0, 10, -50), vm.Vector3.all(2)), isFalse);
    // Box above frustum casting shadow down into view must be kept by castsIntoView.
    expect(cull.sees(vm.Vector3(6, 20, -4), vm.Vector3.all(2)), isFalse);
    expect(cull.castsIntoView(vm.Vector3(6, 20, -4), vm.Vector3.all(2), maxTravel: 50), isTrue);
  });
}
