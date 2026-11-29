import 'package:test/test.dart';
import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/shape.dart';

void main() {
  test('VoxelShapePrimitive bridges standard VoxelRenderShape and analytical BVH rays', () {
    final origin = vm.Vector3(2, 0, 4);

    // Full cube
    final cube = VoxelRenderShape.cube.toPrimitive();
    expect(cube, isA<FullCubePrimitive>());
    final cubeShape = cube.toAnalyticalShape(origin)!;
    expect(cubeShape.isBox, isTrue);
    expect(cubeShape.rayEntry(vm.Vector3(2.5, 0.5, 2.0), vm.Vector3(0, 0, 1)), closeTo(2.0, 1e-6));

    // Rounded box
    final rounded = VoxelRenderShape.cube.toPrimitive(cornerRadius: 0.25);
    expect(rounded, isA<RoundedBoxPrimitive>());
    final roundedShape = rounded.toAnalyticalShape(origin)!;
    expect(roundedShape.isBox, isFalse);
    // Corner air is preserved.
    expect(roundedShape.rayEntry(vm.Vector3(2.01, 0.01, 2.0), vm.Vector3(0, 0, 1)), isNull);
    expect(roundedShape.rayEntry(vm.Vector3(2.5, 0.5, 2.0), vm.Vector3(0, 0, 1)), closeTo(2.0, 1e-6));

    // Compound boxes (stairsN: lower half + north upper half)
    final stairs = const VoxelRenderShape.standard(VoxelShapeKind.stairsN).toPrimitive();
    expect(stairs, isA<CompoundBoxesPrimitive>());
    final stairsShape = stairs.toAnalyticalShape(origin)!;
    // South upper quadrant (z in [4.5..5.0], y in [0.5..1.0]) is empty air.
    expect(stairsShape.rayEntry(vm.Vector3(2.5, 0.75, 6.0), vm.Vector3(0, 0, -1)), closeTo(1.5, 1e-6));
    // Lower half hits immediately at z = 5.0 (distance 1.0).
    expect(stairsShape.rayEntry(vm.Vector3(2.5, 0.25, 6.0), vm.Vector3(0, 0, -1)), closeTo(1.0, 1e-6));

    // Thin quad returns null analytical solid.
    final flower = const VoxelRenderShape.standard(VoxelShapeKind.flower).toPrimitive();
    expect(flower, isA<ThinQuadPrimitive>());
    expect(flower.toAnalyticalShape(origin), isNull);
  });
}
