import 'dart:convert';
import 'dart:typed_data';

import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';
import 'vox_palette.dart';

/// Rigid integer transform from a MagicaVoxel scene graph node.
final class VoxTransform {
  const VoxTransform._(this._r, this._t);

  /// Creates the identity transform with no rotation or translation.
  factory VoxTransform.identity() => const VoxTransform._([1, 0, 0, 0, 1, 0, 0, 0, 1], [0, 0, 0]);

  factory VoxTransform._flipForSize((int, int, int) size, int flip) {
    final fx = (flip & 1) != 0;
    final fy = (flip & 2) != 0;
    final fz = (flip & 4) != 0;
    return VoxTransform._(
      [fx ? -1 : 1, 0, 0, 0, fy ? -1 : 1, 0, 0, 0, fz ? -1 : 1],
      [
        fx ? (size.$1 - 1) - 2 * (size.$1 ~/ 2) : 0,
        fy ? (size.$2 - 1) - 2 * (size.$2 ~/ 2) : 0,
        fz ? (size.$3 - 1) - 2 * (size.$3 ~/ 2) : 0,
      ],
    );
  }

  /// Parses a transform from MagicaVoxel `_r` and `_t` node attributes.
  factory VoxTransform.fromAttributes(Map<String, String> attrs) {
    final rotation = int.parse(attrs['_r'] ?? '4');
    final a = rotation & 3, b = (rotation >> 2) & 3;
    if (a > 2 || b > 2 || a == b) {
      throw const FormatException('Invalid VOX rotation.');
    }
    final r = List<int>.filled(9, 0);
    r[a] = (rotation & 16) == 0 ? 1 : -1;
    r[3 + b] = (rotation & 32) == 0 ? 1 : -1;
    r[6 + 3 - a - b] = (rotation & 64) == 0 ? 1 : -1;
    final t = (attrs['_t'] ?? '0 0 0').trim().split(_whitespace).map(int.parse).toList();
    if (t.length != 3) throw const FormatException('Invalid VOX translation.');
    return VoxTransform._(r, t);
  }

  static final _whitespace = RegExp(r'\s+');
  final List<int> _r, _t;

  /// Whether the rotation component is the identity matrix.
  bool get isUnrotated => _r[0] == 1 && _r[4] == 1 && _r[8] == 1;

  /// Transforms the integer point `([x], [y], [z])` by this rotation and translation.
  (int, int, int) point(int x, int y, int z) => (
    _r[0] * x + _r[1] * y + _r[2] * z + _t[0],
    _r[3] * x + _r[4] * y + _r[5] * z + _t[1],
    _r[6] * x + _r[7] * y + _r[8] * z + _t[2],
  );

  /// Returns the composite transform applying [child] followed by this transform.
  VoxTransform compose(VoxTransform child) {
    final combined = List<int>.filled(9, 0);
    for (var row = 0; row < 3; row++) {
      for (var col = 0; col < 3; col++) {
        for (var k = 0; k < 3; k++) {
          combined[row * 3 + col] += _r[row * 3 + k] * child._r[k * 3 + col];
        }
      }
    }
    final p = point(child._t[0], child._t[1], child._t[2]);
    return VoxTransform._(combined, [p.$1, p.$2, p.$3]);
  }
}

/// One raw MagicaVoxel SIZE/XYZI model entry.
final class VoxModelPart {
  /// Creates a model part with its [size] and raw packed [voxels].
  const VoxModelPart(this.size, this.voxels);

  /// Model dimensions `(x, y, z)` in MagicaVoxel Z-up coordinates.
  final (int, int, int) size;

  /// Raw XYZI voxel bytes (4 bytes per voxel: `x`, `y`, `z`, `colorIndex`).
  final Uint8List voxels;
}

/// One resolved visible placement in a MagicaVoxel scene.
typedef VoxPlacement = ({int model, VoxTransform transform, String? name});

/// Decoded MagicaVoxel scene: models, palette and resolved placements.
final class VoxScene {
  /// Creates a decoded MagicaVoxel scene.
  const VoxScene({
    required this.models,
    required this.palette,
    required this.placements,
    required this.hiddenObjectNames,
    required this.hasSceneGraph,
  });

  /// Raw model parts indexed by placement model ID.
  final List<VoxModelPart> models;

  /// 256-entry ARGB palette used by the scene.
  final Uint32List palette;

  /// Resolved visible model placements in the scene graph.
  final List<VoxPlacement> placements;

  /// Names of scene graph objects skipped because they or their layers are hidden.
  final List<String> hiddenObjectNames;

  /// Whether the source file contained explicit scene graph nodes (`nTRN`/`nGRP`/`nSHP`).
  final bool hasSceneGraph;

  /// Visits all opaque voxels of [placement] in Y-up right-handed coordinates.
  void walkPlacement(VoxPlacement placement, void Function(int x, int y, int z, int paletteIndex) accept) {
    final part = models[placement.model];
    final data = part.voxels;
    final ox = hasSceneGraph ? part.size.$1 ~/ 2 : 0;
    final oy = hasSceneGraph ? part.size.$2 ~/ 2 : 0;
    final oz = hasSceneGraph ? part.size.$3 ~/ 2 : 0;
    for (var i = 0; i < data.length; i += 4) {
      final color = palette[data[i + 3]];
      if (color >>> 24 == 0) continue;
      if (data[i] >= part.size.$1 || data[i + 1] >= part.size.$2 || data[i + 2] >= part.size.$3) {
        throw const FormatException('Voxel outside SIZE bounds.');
      }
      final p = placement.transform.point(data[i] - ox, data[i + 1] - oy, data[i + 2] - oz);
      // Z-up -> Y-up by a rotation, preserving handedness.
      accept(p.$1, p.$3, -p.$2, data[i + 3]);
    }
  }
}

/// Parses a MagicaVoxel file into models, palette and resolved scene placements.
/// Scene traversal is iterative DFS: no recursive call-stack growth.
/// Parsing / placement is O(file bytes + placed voxels).
VoxScene readVoxScene(Uint8List bytes) {
  final sharedData = ByteData.sublistView(bytes);
  final file = _Cursor(bytes, sharedData, 0, bytes.length);
  if (file.string4() != 'VOX ') throw const FormatException('Not a VOX file.');
  final version = file.u32();
  if (version < 150 || version > 200) {
    throw FormatException('Unsupported VOX version: $version');
  }
  if (bytes.length < 20) throw const FormatException('Truncated VOX chunk.');
  final mainId = file.string4();
  final mainContentLength = file.u32();
  final mainChildrenLength = file.u32();
  if (mainId != 'MAIN' || mainContentLength != 0) {
    throw const FormatException('Invalid VOX MAIN chunk.');
  }
  final mainEnd = 20 + mainChildrenLength;
  if (mainEnd > bytes.length) {
    throw const FormatException('Truncated VOX chunk.');
  }
  final models = <VoxModelPart>[];
  final nodes = <int, _VoxNode>{};
  final hiddenLayers = <int>{};
  int readNodeId(_Cursor cursor) {
    final id = cursor.i32();
    if (nodes.containsKey(id)) {
      throw FormatException('Duplicate VOX scene node: $id.');
    }
    return id;
  }

  Uint32List? palette;
  (int, int, int)? pendingSize;
  final ranges = <(int, int)>[if (mainChildrenLength != 0) (20, mainEnd)];
  while (ranges.isNotEmpty) {
    final (start, end) = ranges.removeLast();
    final cursor = _Cursor(bytes, sharedData, start, end);
    while (cursor.position < end) {
      final id = cursor.string4();
      final contentLength = cursor.u32();
      final childrenLength = cursor.u32();
      final contentEnd = cursor.position + contentLength;
      final chunkEnd = contentEnd + childrenLength;
      if (chunkEnd > end) throw const FormatException('Truncated VOX chunk.');
      final c = _Cursor(bytes, sharedData, cursor.position, contentEnd);
      switch (id) {
        case 'SIZE':
          final size = (c.u32(), c.u32(), c.u32());
          if (size.$1 < 1 || size.$2 < 1 || size.$3 < 1) {
            throw const FormatException('Invalid VOX dimensions.');
          }
          pendingSize = size;
        case 'XYZI':
          final size = pendingSize;
          if (size == null) throw const FormatException('XYZI without SIZE.');
          final count = c.u32();
          c.require(count * 4);
          models.add(VoxModelPart(size, Uint8List.sublistView(bytes, c.position, c.position + count * 4)));
          pendingSize = null;
        case 'RGBA':
          final custom = Uint32List(256);
          for (var i = 1; i <= 256; i++) {
            final r = c.u8(), g = c.u8(), b = c.u8(), a = c.u8();
            if (i < 256) custom[i] = (a << 24) | (r << 16) | (g << 8) | b;
          }
          palette = custom;
        case 'nTRN':
          final nodeId = readNodeId(c);
          final attrs = c.dictionary();
          final child = c.i32();
          c.i32();
          final layer = c.i32();
          final frameCount = c.u32();
          Map<String, String> frame = {};
          for (var i = 0; i < frameCount; i++) {
            final candidate = c.dictionary();
            if (i == 0 || candidate['_f'] == '0') frame = candidate;
          }
          nodes[nodeId] = _VoxNode(
            children: [child],
            name: attrs['_name'],
            layer: layer,
            hidden: attrs['_hidden'] == '1' || frame['_hidden'] == '1',
            transform: VoxTransform.fromAttributes(frame),
          );
        case 'nGRP':
          final nodeId = readNodeId(c);
          final attrs = c.dictionary();
          final count = c.u32();
          nodes[nodeId] = _VoxNode(
            hidden: attrs['_hidden'] == '1',
            children: [for (var i = 0; i < count; i++) c.i32()],
          );
        case 'nSHP':
          final nodeId = readNodeId(c);
          final attrs = c.dictionary();
          final count = c.u32();
          int? model;
          Map<String, String> frame = {};
          for (var i = 0; i < count; i++) {
            final candidate = c.i32();
            final candidateFrame = c.dictionary();
            if (i == 0 || candidateFrame['_f'] == '0') {
              model = candidate;
              frame = candidateFrame;
            }
          }
          var flip = 0;
          final flipRaw = frame['_flip'];
          if (flipRaw != null) {
            final parsed = int.tryParse(flipRaw);
            if (parsed == null || parsed < 0 || parsed > 7) {
              throw const FormatException('Invalid VOX model flip.');
            }
            flip = parsed;
          }
          nodes[nodeId] = _VoxNode(model: model, hidden: attrs['_hidden'] == '1', flip: flip);
        case 'LAYR':
          final layer = c.i32();
          if (c.dictionary()['_hidden'] == '1') hiddenLayers.add(layer);
        default:
          // Unknown / rendering / animation chunks remain skippable.
          break;
      }
      if (childrenLength != 0) ranges.add((contentEnd, chunkEnd));
      cursor.position = chunkEnd;
    }
  }
  if (models.isEmpty) throw const FormatException('VOX contains no models.');

  final placements = <VoxPlacement>[];
  final hiddenObjectNames = <String>[];
  if (nodes.isEmpty) {
    placements.add((model: 0, transform: VoxTransform.identity(), name: null));
  } else {
    final referenced = {for (final node in nodes.values) ...node.children};
    final roots = nodes.keys.where((id) => !referenced.contains(id)).toList();
    final active = <int>{};
    final reached = <int>{};
    final stack = <({int id, VoxTransform transform, bool exit, bool hidden, String? name})>[
      for (final id in roots) (id: id, transform: VoxTransform.identity(), exit: false, hidden: false, name: null),
    ];
    while (stack.isNotEmpty) {
      final visit = stack.removeLast();
      if (visit.exit) {
        active.remove(visit.id);
        continue;
      }
      final node = nodes[visit.id];
      if (node == null) throw const FormatException('Missing VOX scene node.');
      if (!active.add(visit.id)) {
        throw const FormatException('Cyclic VOX scene graph.');
      }
      reached.add(visit.id);
      stack.add((id: visit.id, transform: visit.transform, exit: true, hidden: visit.hidden, name: null));
      final hidden = visit.hidden || node.hidden || hiddenLayers.contains(node.layer);
      final transform = hidden ? visit.transform : visit.transform.compose(node.transform);
      final name = node.name ?? visit.name;
      final model = node.model;
      if (model != null) {
        if (model < 0 || model >= models.length) {
          throw const FormatException('Missing VOX model.');
        }
        if (!hidden) {
          final placementTransform = node.flip != 0
              ? transform.compose(VoxTransform._flipForSize(models[model].size, node.flip))
              : transform;
          placements.add((model: model, transform: placementTransform, name: name));
        } else if (name != null) {
          hiddenObjectNames.add(name);
        }
      }
      for (final child in node.children.reversed) {
        stack.add((id: child, transform: transform, exit: false, hidden: hidden, name: name));
      }
    }
    if (reached.length != nodes.length) {
      throw const FormatException('Cyclic VOX scene graph.');
    }
  }

  return VoxScene(
    models: models,
    palette: palette ?? defaultVoxPalette(),
    placements: placements,
    hiddenObjectNames: hiddenObjectNames,
    hasSceneGraph: nodes.isNotEmpty,
  );
}

/// Reads voxel data, palettes and static scene placements from MagicaVoxel
/// files into a padded [VoxelModel].
VoxelModel readVox(Uint8List bytes, {void Function(List<ChunkKey>)? onChunkInsertionOrder}) {
  final scene = readVoxScene(bytes);
  var minX = 0, minY = 0, minZ = 0, maxX = 0, maxY = 0, maxZ = 0;
  var first = true;
  void walk(void Function(int x, int y, int z, int color) accept) {
    for (final placement in scene.placements) {
      scene.walkPlacement(placement, accept);
    }
  }

  walk((x, y, z, _) {
    if (first) {
      minX = maxX = x;
      minY = maxY = y;
      minZ = maxZ = z;
      first = false;
    } else {
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
      if (z < minZ) minZ = z;
      if (z > maxZ) maxZ = z;
    }
  });
  final result = VoxelModel.fromIndexedVoxels(
    width: maxX - minX + 5,
    height: maxY - minY + 9,
    depth: maxZ - minZ + 5,
    palette: VoxelPalette(scene.palette),
    populate: (writer) {
      var hasVisibleBlocks = false;
      walk((x, y, z, index) {
        hasVisibleBlocks = true;
        writer.add(x - minX + 2, y - minY, z - minZ + 2, index);
      });
      if (!hasVisibleBlocks) {
        throw const FormatException('VOX contains no visible blocks.');
      }
      if (onChunkInsertionOrder != null) {
        onChunkInsertionOrder(writer.chunkInsertionOrder);
      }
    },
  );
  result.compact();
  return result;
}

class _VoxNode {
  _VoxNode({
    this.children = const [],
    this.model,
    this.name,
    this.hidden = false,
    this.layer = -1,
    this.flip = 0,
    VoxTransform? transform,
  }) : transform = transform ?? VoxTransform.identity();
  final List<int> children;
  final int? model;
  final String? name;
  final bool hidden;
  final int layer;
  final int flip;
  final VoxTransform transform;
}

class _Cursor {
  _Cursor(this.bytes, this.data, this.position, this.end);
  final Uint8List bytes;
  final ByteData data;
  int position;
  final int end;
  void require(int count) {
    if (count < 0 || position + count > end) {
      throw const FormatException('Truncated VOX data.');
    }
  }

  int u8() {
    require(1);
    return bytes[position++];
  }

  int u32() {
    require(4);
    final v = data.getUint32(position, Endian.little);
    position += 4;
    return v;
  }

  int i32() {
    require(4);
    final v = data.getInt32(position, Endian.little);
    position += 4;
    return v;
  }

  String string4() {
    require(4);
    final v = ascii.decode(Uint8List.sublistView(bytes, position, position + 4));
    position += 4;
    return v;
  }

  String string() {
    final n = u32();
    require(n);
    final v = utf8.decode(Uint8List.sublistView(bytes, position, position + n));
    position += n;
    return v;
  }

  Map<String, String> dictionary() {
    final count = u32();
    return {for (var i = 0; i < count; i++) string(): string()};
  }
}
