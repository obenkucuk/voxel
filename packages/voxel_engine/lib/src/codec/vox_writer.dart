import 'dart:convert';
import 'dart:typed_data';

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';
import 'vox_material.dart';
import 'vox_reader.dart';

Uint8List _words(List<int> values) {
  final data = ByteData(values.length * 4);
  for (var i = 0; i < values.length; i++) {
    data.setInt32(i * 4, values[i], Endian.little);
  }
  return data.buffer.asUint8List();
}

void _validateChunkId(String id) {
  if (id.length != 4) {
    throw ArgumentError.value(id, 'extraChunks', 'Chunk ID must be 4 ASCII characters');
  }
  for (var i = 0; i < 4; i++) {
    final code = id.codeUnitAt(i);
    if (code < 0x20 || code > 0x7F) {
      throw ArgumentError.value(id, 'extraChunks', 'Chunk ID must be 4 ASCII characters');
    }
  }
}

Uint8List _chunk(String id, List<int> payload) {
  _validateChunkId(id);
  return (BytesBuilder(copy: false)
        ..add(ascii.encode(id))
        ..add(_words([payload.length, 0]))
        ..add(payload))
      .takeBytes();
}

Uint8List _dict(Map<String, String> attrs) {
  final out = BytesBuilder(copy: false)..add(_words([attrs.length]));
  for (final entry in attrs.entries) {
    final k = utf8.encode(entry.key);
    final v = utf8.encode(entry.value);
    out
      ..add(_words([k.length]))
      ..add(k)
      ..add(_words([v.length]))
      ..add(v);
  }
  return out.takeBytes();
}

Uint8List _wrapVoxMain(Uint8List body) =>
    (BytesBuilder(copy: false)
          ..add(ascii.encode('VOX '))
          ..add(_words([150]))
          ..add(ascii.encode('MAIN'))
          ..add(_words([0, body.length]))
          ..add(body))
        .takeBytes();

/// MagicaVoxel 150 export of geometry/colors, optionally appending [extraChunks]
/// after `RGBA`. SIZE retains authored dimensions.
Uint8List writeVox(VoxelModel model, {List<ChunkKey>? insertionOrder, List<VoxCustomChunk> extraChunks = const []}) {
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
  final rgba = Uint8List(1024);
  for (final entry in palette.entries) {
    final offset = (entry.value - 1) * 4, color = entry.key;
    rgba[offset] = (color >> 16) & 255;
    rgba[offset + 1] = (color >> 8) & 255;
    rgba[offset + 2] = color & 255;
    rgba[offset + 3] = 255;
  }
  final xyzi = BytesBuilder(copy: false)
    ..add(_words([model.blockCount]))
    ..add(cells);
  final children = BytesBuilder(copy: false)
    ..add(_chunk('SIZE', _words([model.width, model.depth, model.height])))
    ..add(_chunk('XYZI', xyzi.takeBytes()))
    ..add(_chunk('RGBA', rgba));
  for (final extra in extraChunks) {
    children.add(_chunk(extra.id, extra.content));
  }
  return _wrapVoxMain(children.takeBytes());
}

/// Encodes engine Y-up [cells] (`1..255` palette indices) within bounds
/// `([width], [height], [depth])` into a MagicaVoxel Z-up [VoxModelPart].
VoxModelPart encodeVoxModelPart(
  int width,
  int height,
  int depth,
  Iterable<({int x, int y, int z, int colorIndex})> cells,
) {
  if (width < 1 || width > 256 || height < 1 || height > 256 || depth < 1 || depth > 256) {
    throw ArgumentError('VOX model dimensions must be in 1..256');
  }
  final bytes = BytesBuilder(copy: false);
  for (final c in cells) {
    if (c.x < 0 || c.x >= width || c.y < 0 || c.y >= height || c.z < 0 || c.z >= depth) {
      throw RangeError('Cell (${c.x}, ${c.y}, ${c.z}) outside ($width, $height, $depth)');
    }
    if (c.colorIndex < 1 || c.colorIndex > 255) {
      throw RangeError.range(c.colorIndex, 1, 255, 'colorIndex');
    }
    bytes.addByte(c.x);
    bytes.addByte(depth - 1 - c.z);
    bytes.addByte(c.y);
    bytes.addByte(c.colorIndex);
  }
  return VoxModelPart((width, depth, height), bytes.takeBytes());
}

/// Serializes a complete [VoxScene] (multi-model `SIZE`/`XYZI`, scene graph
/// `nTRN`/`nGRP`/`nSHP`, `LAYR`, `RGBA`, `IMAP`, `MATL`, `rCAM`, and custom
/// chunks) into MagicaVoxel 150 format.
Uint8List writeVoxScene(VoxScene scene, {List<VoxCustomChunk>? extraChunks}) {
  if (scene.models.isEmpty) {
    throw ArgumentError('VoxScene must contain at least one model');
  }
  if (scene.palette.length != 256) {
    throw ArgumentError.value(scene.palette.length, 'scene.palette', 'Expected 256 palette entries');
  }
  if (scene.indexMap != null && scene.indexMap!.length != 256) {
    throw ArgumentError.value(scene.indexMap!.length, 'scene.indexMap', 'Expected 256 IMAP entries');
  }

  final children = BytesBuilder(copy: false);
  for (final part in scene.models) {
    final (sx, sy, sz) = part.size;
    if (sx < 1 || sx > 256 || sy < 1 || sy > 256 || sz < 1 || sz > 256) {
      throw ArgumentError('VOX model dimensions must be in 1..256');
    }
    if (part.voxels.length % 4 != 0) {
      throw ArgumentError('VoxModelPart.voxels length must be a multiple of 4');
    }
    children.add(_chunk('SIZE', _words([sx, sy, sz])));
    final xyzi = BytesBuilder(copy: false)
      ..add(_words([part.voxels.length ~/ 4]))
      ..add(part.voxels);
    children.add(_chunk('XYZI', xyzi.takeBytes()));
  }

  final objects = scene.objects.isNotEmpty
      ? scene.objects
      : [for (final p in scene.placements) VoxSceneObject(model: p.model, transform: p.transform, name: p.name)];

  final needsSceneGraph =
      scene.hasSceneGraph ||
      objects.length > 1 ||
      scene.layers.isNotEmpty ||
      objects.any(
        (o) =>
            o.name != null ||
            !o.transform.isUnrotated ||
            o.transform.translation != (0, 0, 0) ||
            o.hidden ||
            o.flip != 0 ||
            o.layerId >= 0,
      );

  if (needsSceneGraph) {
    for (final obj in objects) {
      if (obj.model < 0 || obj.model >= scene.models.length) {
        throw RangeError.range(obj.model, 0, scene.models.length - 1, 'obj.model');
      }
      if (obj.flip < 0 || obj.flip > 7) {
        throw RangeError.range(obj.flip, 0, 7, 'obj.flip');
      }
    }
    final rootTrn = BytesBuilder(copy: false)
      ..add(_words([0]))
      ..add(_dict(const {}))
      ..add(_words([1, -1, -1, 1]))
      ..add(_dict(const {}));
    children.add(_chunk('nTRN', rootTrn.takeBytes()));

    final grp = BytesBuilder(copy: false)
      ..add(_words([1]))
      ..add(_dict(const {}))
      ..add(_words([objects.length, for (var i = 0; i < objects.length; i++) 2 + 2 * i]));
    children.add(_chunk('nGRP', grp.takeBytes()));

    for (var i = 0; i < objects.length; i++) {
      final obj = objects[i];
      final trnId = 2 + 2 * i;
      final shpId = trnId + 1;
      final trnAttrs = <String, String>{if (obj.name != null) '_name': obj.name!, if (obj.hidden) '_hidden': '1'};
      final trn = BytesBuilder(copy: false)
        ..add(_words([trnId]))
        ..add(_dict(trnAttrs))
        ..add(_words([shpId, -1, obj.layerId, 1]))
        ..add(_dict(obj.transform.toAttributes()));
      children.add(_chunk('nTRN', trn.takeBytes()));

      final shpFrame = <String, String>{if (obj.flip != 0) '_flip': '${obj.flip}'};
      final shp = BytesBuilder(copy: false)
        ..add(_words([shpId]))
        ..add(_dict(const {}))
        ..add(_words([1, obj.model]))
        ..add(_dict(shpFrame));
      children.add(_chunk('nSHP', shp.takeBytes()));
    }
  }

  final layerIds = scene.layers.keys.toList()..sort();
  for (final id in layerIds) {
    final layer = scene.layers[id]!;
    final layr = BytesBuilder(copy: false)
      ..add(_words([layer.id]))
      ..add(_dict(layer.toAttributes()))
      ..add(_words([-1]));
    children.add(_chunk('LAYR', layr.takeBytes()));
  }

  final rgba = Uint8List(1024);
  for (var i = 1; i < 256; i++) {
    final color = scene.palette[i];
    final offset = (i - 1) * 4;
    rgba[offset] = (color >>> 16) & 0xFF;
    rgba[offset + 1] = (color >>> 8) & 0xFF;
    rgba[offset + 2] = color & 0xFF;
    rgba[offset + 3] = (color >>> 24) & 0xFF;
  }
  children.add(_chunk('RGBA', rgba));

  final indexMap = scene.indexMap;
  if (indexMap != null) {
    children.add(_chunk('IMAP', indexMap));
  }

  void writeMatl(int rawId, VoxMaterial mat) {
    final matl = BytesBuilder(copy: false)
      ..add(_words([rawId]))
      ..add(_dict(mat.toAttributes()));
    children.add(_chunk('MATL', matl.takeBytes()));
  }

  for (var id = 1; id < 256; id++) {
    final mat = scene.materials[id];
    if (!mat.isDefaultDiffuse) {
      writeMatl(id, mat);
    }
  }
  final mat0 = scene.materials[0];
  if (!mat0.isDefaultDiffuse) {
    writeMatl(256, mat0);
  }

  for (final cam in scene.cameras) {
    final rcam = BytesBuilder(copy: false)
      ..add(_words([cam.id]))
      ..add(_dict(cam.toAttributes()));
    children.add(_chunk('rCAM', rcam.takeBytes()));
  }

  for (final extra in extraChunks ?? scene.customChunks) {
    children.add(_chunk(extra.id, extra.content));
  }

  return _wrapVoxMain(children.takeBytes());
}
