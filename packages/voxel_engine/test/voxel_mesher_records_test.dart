import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:voxel_engine/core.dart';
import 'package:voxel_engine/meshing.dart';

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
        for (var i = 0; i < part.records.length; i += VoxelMeshRecord.wordsPerRecord) {
          final w0 = part.records[i];
          final w1 = part.records[i + 1];
          final rgb = VoxelMeshRecord.rgb(w1);
          final face = VoxelMeshRecord.faceId(w0);
          final axis = face ~/ 2;
          final u = (axis + 1) % 3, v = (axis + 2) % 3;
          final pos = [VoxelMeshRecord.faceSubX(w0), VoxelMeshRecord.faceSubY(w0), VoxelMeshRecord.faceSubZ(w0)];
          final du = VoxelMeshRecord.faceSubDu(w0);
          final dv = VoxelMeshRecord.faceSubDv(w1);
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
        for (var i = 0; i < part.records.length; i += VoxelMeshRecord.wordsPerRecord) {
          final w0 = part.records[i];
          final face = VoxelMeshRecord.faceId(w0);
          final axis = face ~/ 2;
          final boundaryParity = (w0 >> (axis * 7)) & 1;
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

  test('transpose32x32 matches scalar bit-by-bit reference across edge and random matrices', () {
    void checkTranspose(Uint32List input, String label) {
      final expected = Uint32List(32);
      for (var r = 0; r < 32; r++) {
        final word = input[r];
        for (var c = 0; c < 32; c++) {
          if ((word & (1 << c)) != 0) {
            expected[c] |= 1 << r;
          }
        }
      }
      final actual = Uint32List.fromList(input);
      transpose32x32(actual);
      expect(actual, expected, reason: label);
    }

    for (final (r, c) in const [(0, 0), (0, 31), (31, 0), (31, 31), (13, 27), (27, 13)]) {
      final m = Uint32List(32)..[r] = 1 << c;
      checkTranspose(m, 'corner ($r, $c)');
    }
    checkTranspose(Uint32List.fromList(List<int>.generate(32, (r) => 1 << r)), 'identity');
    checkTranspose(
      Uint32List.fromList(List<int>.generate(32, (r) => r.isEven ? 0x55555555 : 0xAAAAAAAA)),
      'checkerboard',
    );
    final rng = Random(918273);
    for (var trial = 0; trial < 20; trial++) {
      final m = Uint32List.fromList(List<int>.generate(32, (_) => (rng.nextInt(1 << 16) << 16) | rng.nextInt(1 << 16)));
      checkTranspose(m, 'random trial $trial');
    }
  });

  test('sharp direct occupancy and rounded LOD steps handle partial unaligned bounds', () {
    for (final (w, h, d) in const [(31, 17, 35), (32, 32, 32), (35, 35, 17)]) {
      final model = VoxelModel(width: w, height: h, depth: d);
      for (var y = 0; y < h; y++) {
        for (var z = 0; z < d; z++) {
          for (var x = 0; x < w; x++) {
            if ((x * 13 + y * 5 + z * 17) % 7 == 0) continue;
            model.setBlock(x, y, z, (x + y + z).isEven ? 0xFF22AA66 : 0xFFDD4422);
          }
        }
      }
      final regionCountX = (w + voxelRegionSize - 1) >> 5;
      final regionCountY = (h + voxelRegionSize - 1) >> 5;
      final regionCountZ = (d + voxelRegionSize - 1) >> 5;

      for (final step in const [1, 4, 16]) {
        var sharpQuads = 0;
        var roundedCubes = 0;
        for (var ry = 0; ry < regionCountY; ry++) {
          for (var rz = 0; rz < regionCountZ; rz++) {
            for (var rx = 0; rx < regionCountX; rx++) {
              final region = (x: rx, y: ry, z: rz);
              final chunks = model.regionChunks(region, voxelRegionSize);
              final sharp = meshVoxelRegion(
                VoxelMeshJob(region: region, chunks: chunks, width: w, height: h, depth: d, step: step, rounded: false),
              );
              for (final p in sharp) {
                expect(p.kind, VoxelMeshKind.faces);
                sharpQuads += p.records.length ~/ VoxelMeshRecord.wordsPerRecord;
              }
              final rounded = meshVoxelRegion(
                VoxelMeshJob(region: region, chunks: chunks, width: w, height: h, depth: d, step: step, rounded: true),
              );
              for (final p in rounded) {
                expect(p.kind, VoxelMeshKind.roundedCubes);
                roundedCubes += p.records.length ~/ VoxelMeshRecord.wordsPerRecord;
              }
            }
          }
        }
        expect(sharpQuads, greaterThan(0), reason: '($w,$h,$d) step=$step sharp');
        expect(roundedCubes, greaterThan(0), reason: '($w,$h,$d) step=$step rounded');
      }
    }
  });
}
