import 'package:voxel_engine/src/meshing/voxel_mesh_invalidation.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

void main() {
  final model = VoxelModel(width: 96, height: 96, depth: 96);
  const chunk = (x: 1, y: 1, z: 1);
  const far = (x: 1, y: 1, z: 1);
  VoxelMeshInvalidation plan(List<VoxelCell>? cells, {Set<ChunkKey> chunks = const {chunk}}) =>
      VoxelMeshInvalidation(model, VoxelChange(chunks: chunks, cells: cells));
  Set<ChunkKey> affected(VoxelMeshInvalidation p, int step, {bool rounded = true, bool backing = true}) =>
      p.regions.where((r) => p.affects(r, step: step, rounded: rounded, backing: backing)).toSet();

  test('precise edits keep discovery broad but restrict actual mesh inputs', () {
    final p = plan([(x: 20, y: 20, z: 20)]);
    expect(p.regions, hasLength(8));
    expect(affected(p, 1), {(x: 0, y: 0, z: 0)});
    expect(affected(p, 4), {(x: 0, y: 0, z: 0)});
    expect(affected(p, 16), p.regions);
  });

  test('face edge and corner boundaries include diagonal receivers', () {
    expect(affected(plan([(x: 31, y: 20, z: 20)]), 1), hasLength(2));
    expect(affected(plan([(x: 31, y: 31, z: 20)]), 1), hasLength(4));
    expect(affected(plan([(x: 31, y: 31, z: 31)]), 1), hasLength(8));
    expect(affected(plan([(x: 32, y: 32, z: 32)], chunks: {(x: 2, y: 2, z: 2)}), 1), hasLength(8));
    expect(affected(plan([(x: 0, y: 0, z: 0)], chunks: {(x: 0, y: 0, z: 0)}), 1), {(x: 0, y: 0, z: 0)});
  });

  test('rounded and backed coarse samples use their complete LOD halo', () {
    for (final step in [1, 2, 4, 8, 16]) {
      final inside = plan([(x: 32 - step, y: 20, z: 20)]);
      final outside = plan([(x: 31 - step, y: 20, z: 20)], chunks: {VoxelModel.chunkOf(31 - step, 20, 20)});
      expect(inside.affects((x: 1, y: 0, z: 0), step: step, rounded: true, backing: false), isTrue);
      expect(outside.affects((x: 1, y: 0, z: 0), step: step, rounded: true, backing: false), isFalse);
    }
    final p = plan([(x: 20, y: 20, z: 20)]);
    expect(p.affects(far, step: 32, rounded: false, backing: false), isFalse);
    expect(p.affects(far, step: 32, rounded: false, backing: true), isTrue);
    expect(p.affects(far, step: 32, rounded: true, backing: false), isTrue);
  });

  test('unknown oversized and structurally incomplete cell lists fall back', () {
    for (final cells in <List<VoxelCell>?>[
      null,
      [],
      List.filled(VoxelChange.maxTrackedCells + 1, (x: 20, y: 20, z: 20)),
      [(x: -1, y: 20, z: 20)],
      [(x: 96, y: 20, z: 20)],
      [(x: 40, y: 20, z: 20)],
    ]) {
      final p = plan(cells);
      expect(affected(p, 1), p.regions);
    }
    final missingChunk = plan([(x: 20, y: 20, z: 20)], chunks: {chunk, (x: 2, y: 2, z: 2)});
    expect(affected(missingChunk, 1), missingChunk.regions);
  });

  test('validated cells form a snapshot and support multi-chunk transactions', () {
    final cells = <VoxelCell>[(x: 20, y: 20, z: 20), (x: 50, y: 50, z: 50)];
    final p = plan(cells, chunks: {chunk, (x: 3, y: 3, z: 3)});
    cells.clear();
    expect(affected(p, 1), {(x: 0, y: 0, z: 0), (x: 1, y: 1, z: 1)});
  });
}
