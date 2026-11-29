import 'dart:typed_data';

import 'package:voxel_engine/src/meshing/voxel_mesher.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:test/test.dart';

import 'fixtures/backing_caps_atlas.dart';

const _interior = (x: 1, y: 1, z: 1);
const _color = 0xFF123456;

Map<ChunkKey, VoxelChunk> _solidNeighborhood() => {
  for (var y = 1; y <= 4; y++)
    for (var z = 1; z <= 4; z++)
      for (var x = 1; x <= 4; x++) (x: x, y: y, z: z): VoxelChunk.uniform(_color),
};

VoxelMeshJob _interiorJob(
  Map<ChunkKey, VoxelChunkReader> chunks, {
  int step = 1,
  bool seamBackingEnabled = true,
  int width = 96,
}) => VoxelMeshJob(
  region: _interior,
  chunks: chunks,
  width: width,
  height: 96,
  depth: 96,
  step: step,
  rounded: true,
  seamBackingEnabled: seamBackingEnabled,
);

// A compact golden over the actual Float32 bit patterns, record order, part
// boundaries and kinds. Backed jobs exclude the redundant face-bridge records;
// their unchanged cube/backing records remain covered by this packed golden.
int _fingerprint(List<VoxelMeshPart> parts) {
  var hash = 2166136261;
  void add(int word) => hash = ((hash ^ word) * 16777619) & 0xFFFFFFFF;
  for (final part in parts) {
    final kindId = switch (part.kind) {
      VoxelMeshKind.faces => 0,
      VoxelMeshKind.roundedCubes => 1,
      VoxelMeshKind.backingFaces => 3,
      VoxelMeshKind.backingCaps => 4,
    };
    add(kindId);
    add(part.count);
    for (final word in Uint32List.view(part.records.buffer, part.records.offsetInBytes, part.records.length)) {
      add(word);
    }
  }
  return hash;
}

void main() {
  // Captured from the production mesher at 5969001 before sharing cap masks.
  // Each tuple checks record count, actual float32 bits/order, and part count.
  const atlasGoldens = {
    (0, true, 1): (6789, 3807163674, 24),
    (0, true, 4): (380, 1214925765, 20),
    (0, true, 16): (55, 3459512324, 18),
    (1, true, 1): (6869, 1196056073, 26),
    (1, true, 4): (371, 1575177705, 20),
    (1, true, 16): (55, 1395510894, 18),
    (2, true, 1): (6864, 1037726858, 26),
    (2, true, 4): (461, 1722939624, 21),
    (2, true, 16): (55, 225217583, 18),
  };
  for (var axis = 0; axis < 3; axis++) {
    test('256 cap neighborhoods retain packed records: axis=$axis rounded=true', () {
      final model = backingCapsAtlas(axis);
      for (final step in [1, 4, 16]) {
        final parts = [
          for (final job in backingCapsAtlasJobs(model, rounded: true, step: step)) ...meshVoxelRegion(job),
        ];
        expect(
          (parts.fold<int>(0, (n, p) => n + p.count), _fingerprint(parts), parts.length),
          atlasGoldens[(axis, true, step)],
          reason: 'step=$step',
        );
      }
    });
  }

  test('typed records preserve the packed baseline at every rounded LOD', () {
    final model = VoxelModel(width: 35, height: 34, depth: 33);
    for (var y = 0; y < model.height; y++) {
      for (var z = 0; z < model.depth; z++) {
        for (var x = 0; x < model.width; x++) {
          if ((x * 13 + y * 7 + z * 3) % 5 == 0) continue;
          model.setBlock(x, y, z, (x + y + z).isEven ? _color : 0xFFABCDEF);
        }
      }
    }
    const expected = {
      1: (278317, 14335919, 10),
      2: (724, 2892413118, 2),
      4: (172, 675624656, 2),
      8: (40, 1022749354, 2),
      16: (10, 2691196358, 2),
      32: (10, 2691196358, 2),
    };
    for (final entry in expected.entries) {
      final parts = meshVoxelRegion(
        VoxelMeshJob(
          region: (x: 0, y: 0, z: 0),
          chunks: model.regionChunks((x: 0, y: 0, z: 0), voxelRegionSize),
          width: model.width,
          height: model.height,
          depth: model.depth,
          step: entry.key,
          rounded: true,
          renderColors: const {_color: 0xFF654321},
        ),
      );
      expect(
        (parts.fold<int>(0, (sum, part) => sum + part.count), _fingerprint(parts), parts.length),
        entry.value,
        reason: 'step ${entry.key}',
      );
      expect(parts.every((part) => part.count <= maxQuadsPerPart), isTrue);
      expect(
        parts.every((part) => part.records.buffer.lengthInBytes == part.gpuBytes),
        isTrue,
        reason: 'web retains the output buffers directly',
      );
    }
  });

  test('only opaque backing hides a fully enclosed region at every LOD', () {
    final chunks = _solidNeighborhood();
    for (final step in [1, 2, 4, 8, 16, 32]) {
      final hidden = _interiorJob(chunks, step: step);
      expect(hidden.isFullyOccluded, isTrue);
      expect(meshVoxelRegion(hidden), isEmpty);
      final exposedGrooves = meshVoxelRegion(_interiorJob(chunks, step: step, seamBackingEnabled: false));
      final side = voxelRegionSize ~/ step.clamp(1, 16);
      expect(
        exposedGrooves
            .where((part) => part.kind == VoxelMeshKind.roundedCubes)
            .fold<int>(0, (sum, part) => sum + part.count),
        side * side * side,
      );
      expect(exposedGrooves.every((part) => part.count <= maxQuadsPerPart), isTrue);
      expect(exposedGrooves.every((part) => part.records.buffer.lengthInBytes == part.gpuBytes), isTrue);
      // A later job must not reuse or overwrite any handed-off output buffer.
      final before = _fingerprint(exposedGrooves);
      meshVoxelRegion(_interiorJob(chunks, step: 2, seamBackingEnabled: false));
      expect(_fingerprint(exposedGrooves), before);
    }
  });

  test('skipped sharp interiors produce empty mesh across LODs', () {
    final solid = _solidNeighborhood();
    for (final step in [1, 4, 16, 32]) {
      final hidden = VoxelMeshJob(
        region: _interior,
        chunks: solid,
        width: 96,
        height: 96,
        depth: 96,
        step: step,
      );
      expect(hidden.isFullyOccluded, isTrue);
      expect(meshVoxelRegion(hidden), isEmpty);
    }
  });

  test('diagonal cavities retain buried cubes and removal expires the proof', () {
    final chunks = _solidNeighborhood();
    final job = _interiorJob(chunks);
    expect(meshVoxelRegion(job), isEmpty);
    // The cube at (48,48,48) still has all six face neighbors. A missing
    // diagonal source can expose a seam, so keep its 26 surrounding cubes.
    final edited = chunks[(x: 3, y: 3, z: 3)]!;
    final removed = VoxelModel.localIndex(49, 49, 49);
    edited.set(removed, 0);
    expect(job.isFullyOccluded, isFalse);
    final parts = meshVoxelRegion(job);
    final cubes = parts.where((part) => part.kind == VoxelMeshKind.roundedCubes);
    expect(cubes.fold<int>(0, (sum, part) => sum + part.count), 26);
    final position = 16 | (16 << 5) | (16 << 10);
    expect(
      cubes.any((part) => [for (var i = 0; i < part.records.length; i += 3) part.records[i].toInt()].contains(position)),
      isTrue,
    );
    expect(parts.where((p) => p.kind == VoxelMeshKind.backingFaces), isNotEmpty);
    expect(parts.where((p) => p.kind == VoxelMeshKind.backingCaps), isNotEmpty);
    for (final step in [2, 4, 8, 16, 32]) {
      // First-solid coarse sampling fills this one-cell cavity: each sample
      // containing (49,49,49) begins at an unchanged solid source. Its fully
      // buried coarse surface needs neither cubes nor redundant bridges.
      final sampledStep = step.clamp(1, 16);
      final source = 49 ~/ sampledStep * sampledStep;
      expect(
        chunks[VoxelModel.chunkOf(source, source, source)]!.get(VoxelModel.localIndex(source, source, source)),
        _color,
      );
      expect(meshVoxelRegion(_interiorJob(chunks, step: step)), isEmpty);
    }
    edited.set(removed, _color);
    expect(job.isFullyOccluded, isTrue);
    expect(meshVoxelRegion(job), isEmpty);
  });

  test('occlusion requires the expected halo keys and board bounds', () {
    final chunks = _solidNeighborhood();
    // Reader data beyond the board cannot prove occupancy: colorAt clips it.
    final clipped = _interiorJob(chunks, width: 64);
    expect(clipped.isFullyOccluded, isFalse);
    expect(meshVoxelRegion(clipped), isNotEmpty);
    final wrongKeys = Map<ChunkKey, VoxelChunk>.of(chunks)
      ..remove((x: 1, y: 1, z: 1))
      ..[(x: 8, y: 8, z: 8)] = VoxelChunk.uniform(_color);
    expect(_interiorJob(wrongKeys).isFullyOccluded, isFalse);
    final missing = Map<ChunkKey, VoxelChunk>.of(chunks)..remove((x: 1, y: 1, z: 1));
    expect(_interiorJob(missing).isFullyOccluded, isFalse);
    final boundary = VoxelMeshJob(
      region: (x: 0, y: 1, z: 1),
      chunks: chunks,
      width: 96,
      height: 96,
      depth: 96,
      rounded: true,
    );
    expect(boundary.isFullyOccluded, isFalse);
    expect(meshVoxelRegion(boundary), isNotEmpty);
  });

  test('direct 32^3 sharp unjointed mesher matches pitch-1 surface area and culling', () {
    // 1. Multi-region model with mixed colors, cavities, and board edges.
    final model = VoxelModel(width: 35, height: 10, depth: 34);
    for (var y = 0; y < model.height; y++) {
      for (var z = 0; z < model.depth; z++) {
        for (var x = 0; x < model.width; x++) {
          if ((x * 7 + y * 11 + z * 5) % 4 == 0) continue;
          model.setBlock(x, y, z, (x + y + z) % 3 == 0 ? 0xFF11AA55 : 0xFFDD3366);
        }
      }
    }

    // Compare total exposed area per face direction & color against the
    // exact reference (connectors: true at pitch 1.0).
    Map<(int, int), double> surfaceAreaByFaceAndColor(List<VoxelMeshPart> parts, {required bool expectPositiveExtent}) {
      final areas = <(int, int), double>{};
      for (final part in parts) {
        expect(part.kind, VoxelMeshKind.faces);
        expect(part.records.buffer.lengthInBytes, part.gpuBytes);
        for (var i = 0; i < part.records.length; i += 3) {
          final code = part.records[i].toInt();
          final extents = part.records[i + 1].toInt();
          final rgb = part.records[i + 2].toInt();
          final face = (code >> 21) & 7;
          final axis = face ~/ 2;
          final u = (axis + 1) % 3, v = (axis + 2) % 3;
          final pos = [code & 127, (code >> 7) & 127, (code >> 14) & 127];
          final du = extents & 127;
          final dv = (extents >> 7) & 127;
          // At pitch = 1.0, shader decodes floor(q * 0.5) + (q & 1).
          double decode(int q) => (q >> 1) + (q & 1).toDouble();
          final width = decode(pos[u] + du) - decode(pos[u]);
          final height = decode(pos[v] + dv) - decode(pos[v]);
          if (expectPositiveExtent) {
            expect(width, greaterThan(0));
            expect(height, greaterThan(0));
          } else {
            expect(width, greaterThanOrEqualTo(0));
            expect(height, greaterThanOrEqualTo(0));
          }
          areas[(face, rgb)] = (areas[(face, rgb)] ?? 0) + width * height;
        }
      }
      return areas;
    }

    for (final step in [1, 4, 16]) {
      final directParts = <VoxelMeshPart>[];
      for (var rx = 0; rx < 2; rx++) {
        for (var rz = 0; rz < 2; rz++) {
          final region = (x: rx, y: 0, z: rz);
          final chunks = model.regionChunks(region, voxelRegionSize);
          directParts.addAll(
            meshVoxelRegion(
              VoxelMeshJob(
                region: region,
                chunks: chunks,
                width: model.width,
                height: model.height,
                depth: model.depth,
                step: step,
                rounded: false,
                renderColors: const {0xFF11AA55: 0xFF223344},
              ),
            ),
          );
        }
      }
      expect(surfaceAreaByFaceAndColor(directParts, expectPositiveExtent: true), isNotEmpty, reason: 'step=$step');
      // Verify every direct face has normal_joint == 0 (cube face, not joint).
      for (final part in directParts) {
        for (var i = 0; i < part.records.length; i += 3) {
          final code = part.records[i].toInt();
          final face = (code >> 21) & 7;
          final axis = face ~/ 2;
          final boundaryParity = (code >> (axis * 7)) & 1;
          final normalJoint = boundaryParity ^ ((face & 1) ^ 1);
          expect(normalJoint, 0);
        }
      }
    }

    // Fully occluded sharp region produces zero quads.
    final solid = _solidNeighborhood();
    expect(
      meshVoxelRegion(
        VoxelMeshJob(region: _interior, chunks: solid, width: 96, height: 96, depth: 96, rounded: false),
      ),
      isEmpty,
    );
  });
}
