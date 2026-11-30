import 'dart:convert';
import 'dart:typed_data';

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';
import 'voxel_snapshot_codec.dart';

/// MagicaVoxel 150 export of geometry/colors. Game-only HP, objects and queues
/// remain in the level definition. SIZE retains authored padding; readVox's
/// editor framing is deliberately not used to reconstruct gameplay coordinates.
Uint8List writeVox(VoxelModel model, {List<ChunkKey>? insertionOrder}) {
  if (model.blockCount == 0 || model.width > 256 || model.height > 256 || model.depth > 256) {
    throw ArgumentError('VOX export requires a nonempty model up to 256 per axis');
  }
  final palette = <int, int>{};
  final cells = Uint8List(model.blockCount * 4);
  var position = 0;
  final order = insertionOrder ?? model.chunkKeys.toList();
  if (order.length != model.chunkCount || order.toSet().length != order.length) {
    throw ArgumentError('Expected every source chunk exactly once');
  }
  final orderedCells = order.expand((key) {
    final source = model.chunkReader(key);
    if (source is! VoxelChunk) throw ArgumentError('Missing source chunk');
    return source.entries.map(
      (cell) => (
        x: key.x * 16 + (cell.index & 15),
        y: key.y * 16 + (cell.index >> 8),
        z: key.z * 16 + ((cell.index >> 4) & 15),
        color: cell.color,
      ),
    );
  });
  for (final cell in orderedCells) {
    final index = palette.putIfAbsent(cell.color, () => palette.length + 1);
    if (index > 255) throw ArgumentError('VOX supports 255 opaque colors');
    cells[position++] = cell.x;
    cells[position++] = model.depth - 1 - cell.z;
    cells[position++] = cell.y;
    cells[position++] = index;
  }
  Uint8List words(List<int> values) {
    final data = ByteData(values.length * 4);
    for (var i = 0; i < values.length; i++) {
      data.setUint32(i * 4, values[i], Endian.little);
    }
    return data.buffer.asUint8List();
  }

  Uint8List chunk(String id, List<int> payload) =>
      (BytesBuilder(copy: false)
            ..add(ascii.encode(id))
            ..add(words([payload.length, 0]))
            ..add(payload))
          .takeBytes();
  final rgba = Uint8List(1024);
  for (final entry in palette.entries) {
    final offset = (entry.value - 1) * 4, color = entry.key;
    rgba[offset] = (color >> 16) & 255;
    rgba[offset + 1] = (color >> 8) & 255;
    rgba[offset + 2] = color & 255;
    rgba[offset + 3] = 255;
  }
  final xyzi = BytesBuilder(copy: false)
    ..add(words([model.blockCount]))
    ..add(cells);
  final children = BytesBuilder(copy: false)
    ..add(chunk('SIZE', words([model.width, model.depth, model.height])))
    ..add(chunk('XYZI', xyzi.takeBytes()))
    ..add(chunk('RGBA', rgba));
  // Standard VOX readers ignore this optional application chunk. Geometry is
  // still entirely in XYZI; metadata only preserves historical edit counters.
  children.add(
    chunk(
      'CUBE',
      utf8.encode(
        jsonEncode({
          'version': 1,
          'fingerprint': VoxelSnapshotCodec.fingerprint(model),
          'revision': model.revision,
          'durabilityRevision': model.durabilityRevision,
          'chunks': [
            for (final key in order) [key.x, key.y, key.z, model.chunkRevision(key)],
          ],
        }),
      ),
    ),
  );
  final body = children.takeBytes();
  return (BytesBuilder(copy: false)
        ..add(ascii.encode('VOX '))
        ..add(words([150]))
        ..add(ascii.encode('MAIN'))
        ..add(words([0, body.length]))
        ..add(body))
      .takeBytes();
}
