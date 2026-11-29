// Pure Dart/native/JS geometry verification, without Flutter or file loading.
// ignore_for_file: avoid_print
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:voxel_engine/meshing.dart';
import 'package:voxel_engine/core.dart';

String signature(List<VoxelMeshPart> parts) {
  final bytes = BytesBuilder(copy: false);
  for (final part in parts) {
    bytes.add(
      (ByteData(8)
            ..setUint32(0, part.kind.index, Endian.little)
            ..setUint32(4, part.gpuBytes, Endian.little))
          .buffer
          .asUint8List(),
    );
    bytes.add(Uint8List.view(part.records.buffer, part.records.offsetInBytes, part.records.lengthInBytes));
  }
  return sha256.convert(bytes.takeBytes()).toString();
}

List<ChunkKey> regions(VoxelModel model, bool backing) {
  final result = <ChunkKey>{};
  for (final key in model.chunkKeys) {
    final x = key.x >> 1, y = key.y >> 1, z = key.z >> 1;
    for (var ry = backing && key.y.isEven ? y - 1 : y; ry <= y; ry++) {
      for (var rz = backing && key.z.isEven ? z - 1 : z; rz <= z; rz++) {
        for (var rx = backing && key.x.isEven ? x - 1 : x; rx <= x; rx++) {
          if (rx >= 0 && ry >= 0 && rz >= 0) {
            result.add((x: rx, y: ry, z: rz));
          }
        }
      }
    }
  }
  return result.toList()..sort((a, b) {
    final x = a.x.compareTo(b.x);
    if (x != 0) return x;
    final y = a.y.compareTo(b.y);
    return y != 0 ? y : a.z.compareTo(b.z);
  });
}

void main() {
  final fixtures = <({String name, VoxelModel model})>[];
  for (var axis = 0; axis < 3; axis++) {
    for (final hole in [-1, 15, 16, 31, 32]) {
      final size = [3, 3, 3]..[axis] = 65;
      final model = VoxelModel(width: size[0], height: size[1], depth: size[2]);
      for (var span = 0; span < 65; span++) {
        if (span == hole) continue;
        for (var side = 0; side < 2; side++) {
          final cell = [0, 0, 0]
            ..[axis] = span
            ..[(axis + 1) % 3] = side
            ..[(axis + 2) % 3] = side;
          model.setBlock(cell[0], cell[1], cell[2], 0xffee4477);
        }
      }
      fixtures.add((name: 'strip-axis-$axis-hole-$hole', model: model));
    }
  }
  for (final size in [(32, 3, 32), (35, 5, 33)]) {
    final model = VoxelModel(width: size.$1, height: size.$2, depth: size.$3);
    for (var y = 0; y < model.height; y++) {
      for (var z = 0; z < model.depth; z++) {
        for (var x = 0; x < model.width; x++) {
          if (size.$1 == 35 && (x * 19 + y * 7 + z * 13) % 5 == 0) continue;
          model.setBlock(x, y, z, (x + y + z) % 3 == 0 ? 0xff22bb88 : 0xffee4477);
        }
      }
    }
    fixtures.add((name: 'clipped-multicolor-$size', model: model));
  }
  final results = <Object>[];
  var jobs = 0;
  for (final fixture in fixtures) {
    final model = fixture.model;
    for (final rounded in [false, true]) {
      for (final backing in [false, true]) {
        for (final step in [1, 4, 16, 32]) {
          final parts = <VoxelMeshPart>[];
          for (final region in regions(model, backing)) {
            parts.addAll(
              meshVoxelRegion(
                VoxelMeshJob(
                  region: region,
                  chunks: model.regionChunks(region, voxelRegionSize),
                  width: model.width,
                  height: model.height,
                  depth: model.depth,
                  step: step,
                  rounded: rounded,
                  seamBackingEnabled: backing,
                ),
              ),
            );
            jobs++;
          }
          results.add({
            'fixture': fixture.name,
            'rounded': rounded,
            'backing': backing,
            'step': step,
            'hash': signature(parts),
          });
        }
      }
    }
  }
  print(jsonEncode({'jobs': jobs, 'cases': results}));
}
