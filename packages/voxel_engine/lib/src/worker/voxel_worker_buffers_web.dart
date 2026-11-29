import 'dart:typed_data';

import 'package:squadron/squadron.dart';

import '../core/voxel_model.dart';

// Transfer a dedicated buffer: callers and mesher caches retain their storage.
Object packBytes(Uint8List bytes) => Uint8List.fromList(bytes);
Uint8List unpackBytes(Object data) => Squadron.converter.value<Uint8List>()(data);

// Only freshly decoded assets cross this boundary. Preserve ordered chunks and
// revisions; never use this asset transfer for mutable saved-game models.
Object packModel(VoxelModel model) {
  if (model.durabilityOverrides.isNotEmpty) {
    throw StateError('Worker asset transfer requires default durability.');
  }
  return [
    model.width,
    model.height,
    model.depth,
    model.revision,
    model.durabilityRevision,
    for (final key in model.chunkKeys)
      [
        key.x,
        key.y,
        key.z,
        (model.chunkReader(key) as VoxelChunk).revision,
        (model.chunkReader(key) as VoxelChunk).compiledBytes(),
      ],
  ];
}

VoxelModel unpackModel(Object data) {
  final values = data as List;
  final integer = Squadron.converter.value<int>();
  return VoxelModel.fromCompiledChunks(
    width: integer(values[0]),
    height: integer(values[1]),
    depth: integer(values[2]),
    revision: integer(values[3]),
    durabilityRevision: integer(values[4]),
    chunks: values.skip(5).map((value) {
      final row = value as List;
      return (
        key: (x: integer(row[0]), y: integer(row[1]), z: integer(row[2])),
        revision: integer(row[3]),
        bytes: unpackBytes(row[4] as Object),
      );
    }),
  );
}
