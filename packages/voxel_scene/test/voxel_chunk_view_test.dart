import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_scene/voxel_scene.dart';

void main() {
  test('VoxelChunkView merges 12B quads per region with chunk offsets, respects budget, and cleans up', () {
    final table = VoxelBlockTable([
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0),
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.6, g: 0.6, b: 0.6),
    ]);
    final mesher = table.mesher(lighting: false);
    final vol = Uint8List(ChunkSize.volume);
    vol[ChunkSize.index(2, 5, 3)] = 1;

    final chunkA = mesher.buildPacked(0, 0, [vol, ...ChunkMesher.noNeighbours]);
    final chunkB = mesher.buildPacked(1, 0, [vol, ...ChunkMesher.noNeighbours]);

    // Check mergeQuads offset shift bit-exactness.
    final merged = VoxelChunkView.mergeQuads([((x: 0, z: 0), chunkA.solidQuads), ((x: 1, z: 0), chunkB.solidQuads)])!;
    expect(merged.length, chunkA.solidQuads.length + chunkB.solidQuads.length);
    final secondStart = chunkA.solidQuads.length;
    final decodedSecond = TerrainQuadRecord.decode(
      merged[secondStart],
      merged[secondStart + 1],
      merged[secondStart + 2],
    );
    expect(decodedSecond.positions[0], closeTo(18.0, 1e-6)); // x = 2 + 16 = 18

    final defaultView = VoxelChunkView();
    expect(defaultView.regionChunks, 4);
    final merged4 = VoxelChunkView.mergeQuads([((x: 3, z: 3), chunkA.solidQuads)])!;
    final decoded4 = TerrainQuadRecord.decode(merged4[0], merged4[1], merged4[2]);
    expect(decoded4.positions[0], closeTo(50.0, 1e-6)); // x = 2 + 48 = 50
    expect(decoded4.positions[2], closeTo(51.0, 1e-6)); // z = 3 + 48 = 51

    final view = VoxelChunkView(regionChunks: 2);
    expect(view.regionOf((x: -1, z: -1)), (x: -1, z: -1));
    expect(view.regionOf((x: 0, z: 0)), (x: 0, z: 0));
    expect(view.regionOf((x: 1, z: 1)), (x: 0, z: 0));
    expect(view.regionOf((x: 2, z: 0)), (x: 1, z: 0));

    view.apply((x: 0, z: 0), chunkA);
    view.apply((x: 1, z: 0), chunkB);
    view.apply((x: 2, z: 0), mesher.buildPacked(2, 0, [vol, ...ChunkMesher.noNeighbours]));
    expect(view.chunkCount, 3);
    expect(view.pendingRegions, 2);

    // Budget = 0 still guarantees building at least the nearest region.
    view.rebuild((x: 0, z: 0), budgetUsec: 0);
    expect(view.regionCount, 1);
    expect(view.pendingRegions, 1);
    expect(view.totalQuadCount, chunkA.solidQuadCount + chunkB.solidQuadCount);

    view.rebuild((x: 0, z: 0), budgetUsec: 100000);
    expect(view.regionCount, 2);
    expect(view.pendingRegions, 0);

    view.advanceFrame();
    view.remove((x: 2, z: 0));
    view.rebuild((x: 0, z: 0), budgetUsec: 100000);
    expect(view.regionCount, 1);

    // Subsequent rebuild without advanceFrame still succeeds cleanly.
    view.apply((x: 2, z: 0), mesher.buildPacked(2, 0, [vol, ...ChunkMesher.noNeighbours]));
    view.rebuild((x: 0, z: 0), budgetUsec: 100000);
    expect(view.regionCount, 2);

    view.dispose();
    expect(view.regionCount, 0);
    expect(view.chunkCount, 0);
    expect(view.pooledBufferCount, 0);
  });

  test('single-layer edit only rebuilds the dirty layer and skips identical re-applies', () {
    final table = VoxelBlockTable([
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0), // 0 air
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.6, g: 0.6, b: 0.6), // 1 stone
      const VoxelBlockDef(shape: VoxelShapeKind.cross, solid: false, opaque: false, r: 0.2, g: 0.8, b: 0.2), // 2 plant
      const VoxelBlockDef(
        shape: VoxelShapeKind.liquid,
        solid: false,
        opaque: false,
        r: 0.1,
        g: 0.4,
        b: 0.9,
        a: 0.6,
        liquidKind: 0,
      ), // 3 water
    ]);
    final mesher = table.mesher(lighting: false);
    final vol = Uint8List(ChunkSize.volume);
    vol[ChunkSize.index(2, 5, 3)] = 1;
    vol[ChunkSize.index(8, 5, 8)] = 2;
    vol[ChunkSize.index(12, 5, 12)] = 3;

    final view = VoxelChunkView(regionChunks: 2);
    addTearDown(view.dispose);

    final initial = mesher.buildPacked(0, 0, [vol, ...ChunkMesher.noNeighbours]);
    view.apply((x: 0, z: 0), initial);
    view.rebuild((x: 0, z: 0), budgetUsec: 100000);
    // Solid, cutout, and liquid layers built (3 layers).
    expect(view.lastRebuiltLayerCount, 3);

    // Re-applying identical chunk produces 0 pending dirty regions.
    view.apply((x: 0, z: 0), initial);
    expect(view.pendingRegions, 0);

    // Edit only a solid block -> only the solid layer (1 layer) should rebuild!
    vol[ChunkSize.index(3, 5, 3)] = 1;
    final edited = mesher.buildPacked(0, 0, [vol, ...ChunkMesher.noNeighbours]);
    view.apply((x: 0, z: 0), edited);
    expect(view.pendingRegions, 1);
    view.rebuild((x: 0, z: 0), budgetUsec: 100000);
    expect(view.lastRebuiltLayerCount, 1);
    expect(view.totalQuadCount, edited.solidQuadCount + edited.cutoutQuadCount + edited.liquidQuadCount);
  });

  test('VoxelChunkView.updateVisibility culls regions behind solid cave walls using SectionVisibilityMask', () {
    final table = VoxelBlockTable([
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0),
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5),
    ]);
    final mesher = table.mesher(lighting: false);

    // 3 regions along +X (regionChunks: 1):
    // region (0, 0): open air with 1 block (camera here)
    // region (1, 0): completely solid opaque wall (all 8 sections mask == 0)
    // region (2, 0): open room behind wall (must be culled from region 0)
    final openVol = Uint8List(ChunkSize.volume)..[ChunkSize.index(2, 4, 2)] = 1;
    final solidVol = Uint8List(ChunkSize.volume)..fillRange(0, ChunkSize.volume, 1);

    final view = VoxelChunkView(regionChunks: 1);
    addTearDown(view.dispose);

    view.apply((x: 0, z: 0), mesher.buildPacked(0, 0, [openVol, ...ChunkMesher.noNeighbours]));
    view.apply((x: 1, z: 0), mesher.buildPacked(1, 0, [solidVol, ...ChunkMesher.noNeighbours]));
    view.apply((x: 2, z: 0), mesher.buildPacked(2, 0, [openVol, ...ChunkMesher.noNeighbours]));
    view.rebuild((x: 0, z: 0), budgetUsec: 100000);

    expect(view.regionCount, 3);
    view.updateVisibility(Vector3(8, 32, 8));
    expect(view.visibleRegionCount, 2);
    expect(view.culledRegionCount, 1);

    // Moving camera into region (2, 0) flips visibility cleanly.
    view.updateVisibility(Vector3(40, 32, 8));
    expect(view.visibleRegionCount, 2);
    expect(view.culledRegionCount, 1);
  });

  test('VoxelChunkView.updateVisibility keeps off-frustum shadow casters when lightTravel casts into view', () {
    final table = VoxelBlockTable([
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: false, opaque: false, r: 0, g: 0, b: 0, a: 0),
      const VoxelBlockDef(shape: VoxelShapeKind.cube, solid: true, opaque: true, r: 0.5, g: 0.5, b: 0.5),
    ]);
    final mesher = table.mesher(lighting: false);
    final openVol = Uint8List(ChunkSize.volume)..[ChunkSize.index(2, 36, 2)] = 1;

    final view = VoxelChunkView(regionChunks: 1);
    addTearDown(view.dispose);

    // Camera at (8, 28, 8) looking straight down +X toward (40, 28, 8).
    // (0, 0) & (1, 0) are inside the frustum; (1, -1) (-Z side) and (1, 1) (+Z side) are outside.
    for (final pos in const [(x: 0, z: 0), (x: 1, z: 0), (x: 1, z: -1), (x: 1, z: 1)]) {
      view.apply(pos, mesher.buildPacked(pos.x, pos.z, [openVol, ...ChunkMesher.noNeighbours]));
    }
    view.rebuild((x: 0, z: 0), budgetUsec: 100000);

    final camPos = Vector3(8, 28, 8);
    final viewMat = makeViewMatrix(camPos, Vector3(40, 28, 8), Vector3(0, 1, 0));
    final projMat = makePerspectiveMatrix(0.6, 1.0, 1.0, 100.0);
    final frustum = Frustum()..setFromMatrix(projMat.multiplied(viewMat));

    bool isRegionVisible(int rx, int rz) => view.root.children.singleWhere((n) => n.name == 'region_${rx}_$rz').visible;

    // Without lightTravel, both off-frustum side regions (1, -1) and (1, 1) are culled.
    view.updateVisibility(camPos, frustum: frustum);
    expect(isRegionVisible(0, 0), isTrue);
    expect(isRegionVisible(1, 0), isTrue);
    expect(isRegionVisible(1, -1), isFalse);
    expect(isRegionVisible(1, 1), isFalse);

    // Light travelling toward +Z/-Y makes (-Z) region (1, -1) cast shadows into view,
    // while (+Z) region (1, 1) on the opposite side remains culled.
    view.updateVisibility(camPos, frustum: frustum, lightTravel: Vector3(0, -1, 1));
    expect(isRegionVisible(0, 0), isTrue);
    expect(isRegionVisible(1, 0), isTrue);
    expect(isRegionVisible(1, -1), isTrue);
    expect(isRegionVisible(1, 1), isFalse);

    // Reversing horizontal light travel toward -Z/-Y flips which side casts into view.
    view.updateVisibility(camPos, frustum: frustum, lightTravel: Vector3(0, -1, -1));
    expect(isRegionVisible(1, -1), isFalse);
    expect(isRegionVisible(1, 1), isTrue);
  });
}
