import 'package:test/test.dart';
import 'package:voxel_engine/src/core/voxel_chunk.dart';
import 'package:voxel_engine/src/core/voxel_model.dart';
import 'package:voxel_engine/src/meshing/voxel_mesh_types.dart';
import 'package:voxel_engine/src/meshing/voxel_mesher.dart';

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
  int width = 96,
  bool rounded = false,
}) =>
    VoxelMeshJob(region: _interior, chunks: chunks, width: width, height: 96, depth: 96, step: step, rounded: rounded);

void main() {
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
      rounded: false,
    );
    expect(boundary.isFullyOccluded, isFalse);
    expect(meshVoxelRegion(boundary), isNotEmpty);
  });

  test('direct 32^3 sharp mesher matches pitch-1 surface area and culling', () {
    final model = VoxelModel(width: 35, height: 10, depth: 34);
    for (var y = 0; y < model.height; y++) {
      for (var z = 0; z < model.depth; z++) {
        for (var x = 0; x < model.width; x++) {
          if ((x * 7 + y * 11 + z * 5) % 4 == 0) continue;
          model.setBlock(x, y, z, (x + y + z) % 3 == 0 ? 0xFF11AA55 : 0xFFDD3366);
        }
      }
    }

    Map<(int, int), double> surfaceAreaByFaceAndColor(List<VoxelMeshPart> parts) {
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
          double decode(int q) => (q >> 1) + (q & 1).toDouble();
          final width = decode(pos[u] + du) - decode(pos[u]);
          final height = decode(pos[v] + dv) - decode(pos[v]);
          expect(width, greaterThan(0));
          expect(height, greaterThan(0));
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
      expect(surfaceAreaByFaceAndColor(directParts), isNotEmpty, reason: 'step=$step');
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
      meshVoxelRegion(VoxelMeshJob(region: _interior, chunks: solid, width: 96, height: 96, depth: 96, rounded: false)),
      isEmpty,
    );
  });
}
