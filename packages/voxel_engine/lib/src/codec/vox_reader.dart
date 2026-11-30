import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../core/voxel_block_table.dart';
import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_model.dart';
import '../core/voxel_render_shape.dart';
import 'vox_material.dart';
import 'vox_palette.dart';

/// Padding applied around imported MagicaVoxel bounds by [readVox].
@immutable
final class VoxFraming {
  /// Creates non-negative axis padding bounds for [readVox].
  const VoxFraming({
    this.padMinX = 0,
    this.padMaxX = 0,
    this.padMinY = 0,
    this.padMaxY = 0,
    this.padMinZ = 0,
    this.padMaxZ = 0,
  }) : assert(padMinX >= 0 && padMaxX >= 0 && padMinY >= 0 && padMaxY >= 0 && padMinZ >= 0 && padMaxZ >= 0);

  /// Tight bounding box with zero padding on every axis.
  static const VoxFraming tight = VoxFraming();

  /// Legacy editor framing matching the historical `(+4, +8, +4)` board margin.
  static const VoxFraming editor = VoxFraming(padMinX: 2, padMaxX: 2, padMinY: 0, padMaxY: 8, padMinZ: 2, padMaxZ: 2);

  /// Extra empty cells added before minimum X.
  final int padMinX;

  /// Extra empty cells added after maximum X.
  final int padMaxX;

  /// Extra empty cells added below minimum Y.
  final int padMinY;

  /// Extra empty cells added above maximum Y.
  final int padMaxY;

  /// Extra empty cells added before minimum Z.
  final int padMinZ;

  /// Extra empty cells added after maximum Z.
  final int padMaxZ;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is VoxFraming &&
          padMinX == other.padMinX &&
          padMaxX == other.padMaxX &&
          padMinY == other.padMinY &&
          padMaxY == other.padMaxY &&
          padMinZ == other.padMinZ &&
          padMaxZ == other.padMaxZ);

  @override
  int get hashCode => Object.hash(padMinX, padMaxX, padMinY, padMaxY, padMinZ, padMaxZ);
}

/// Rigid integer transform from a MagicaVoxel scene graph node.
@immutable
final class VoxTransform {
  const VoxTransform._(this._r, this._t);

  /// Creates the identity transform with no rotation or translation.
  const VoxTransform.identity() : _r = _identityR, _t = _zeroT;

  /// Creates a transform from a MagicaVoxel [rotationByte] (`4` = identity) and
  /// integer [translation].
  factory VoxTransform({int rotationByte = 4, (int, int, int) translation = (0, 0, 0)}) =>
      VoxTransform._(_parseRotation(rotationByte), [translation.$1, translation.$2, translation.$3]);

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
    final r = _parseRotation(rotation);
    final t = (attrs['_t'] ?? '0 0 0').trim().split(_whitespace).map(int.parse).toList();
    if (t.length != 3) throw const FormatException('Invalid VOX translation.');
    return VoxTransform._(r, t);
  }

  static List<int> _parseRotation(int rotation) {
    final a = rotation & 3, b = (rotation >> 2) & 3;
    if (a > 2 || b > 2 || a == b) {
      throw const FormatException('Invalid VOX rotation.');
    }
    final r = List<int>.filled(9, 0);
    r[a] = (rotation & 16) == 0 ? 1 : -1;
    r[3 + b] = (rotation & 32) == 0 ? 1 : -1;
    r[6 + 3 - a - b] = (rotation & 64) == 0 ? 1 : -1;
    return r;
  }

  static const List<int> _identityR = [1, 0, 0, 0, 1, 0, 0, 0, 1];
  static const List<int> _zeroT = [0, 0, 0];
  static final _whitespace = RegExp(r'\s+');
  final List<int> _r, _t;

  /// Integer translation `(tx, ty, tz)` in MagicaVoxel Z-up coordinates.
  (int, int, int) get translation => (_t[0], _t[1], _t[2]);

  /// Whether the rotation component is the identity matrix.
  bool get isUnrotated => _r[0] == 1 && _r[4] == 1 && _r[8] == 1;

  /// Encodes the rotation matrix into MagicaVoxel's 7-bit packed `_r` byte (`4` for identity).
  int get rotationByte {
    var a = 0;
    while (a < 3 && _r[a] == 0) {
      a++;
    }
    var b = 0;
    while (b < 3 && _r[3 + b] == 0) {
      b++;
    }
    final c = 3 - a - b;
    return a | (b << 2) | (_r[a] < 0 ? 16 : 0) | (_r[3 + b] < 0 ? 32 : 0) | (_r[6 + c] < 0 ? 64 : 0);
  }

  /// Serializes this transform into MagicaVoxel `nTRN` frame attributes.
  Map<String, String> toAttributes() => {
    '_t': '${_t[0]} ${_t[1]} ${_t[2]}',
    if (rotationByte != 4) '_r': '$rotationByte',
  };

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

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! VoxTransform) return false;
    for (var i = 0; i < 9; i++) {
      if (_r[i] != other._r[i]) return false;
    }
    return _t[0] == other._t[0] && _t[1] == other._t[1] && _t[2] == other._t[2];
  }

  @override
  int get hashCode => Object.hashAll([..._r, ..._t]);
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

/// Scene-graph leaf object preserving layer assignment, visibility, and `_flip`.
@immutable
final class VoxSceneObject {
  /// Creates a scene-graph object referencing [model] with optional metadata.
  const VoxSceneObject({
    required this.model,
    this.transform = const VoxTransform.identity(),
    this.name,
    this.layerId = -1,
    this.hidden = false,
    this.flip = 0,
  });

  /// Index into [VoxScene.models].
  final int model;

  /// Pre-flip world transform resolved from ancestor `nTRN` nodes.
  final VoxTransform transform;

  /// Optional object name (`_name`).
  final String? name;

  /// Layer identifier (`-1` when unassigned).
  final int layerId;

  /// Whether this object or any ancestor/layer is hidden.
  final bool hidden;

  /// MagicaVoxel `nSHP` `_flip` bitmask (`0..7`).
  final int flip;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is VoxSceneObject &&
          model == other.model &&
          transform == other.transform &&
          name == other.name &&
          layerId == other.layerId &&
          hidden == other.hidden &&
          flip == other.flip);

  @override
  int get hashCode => Object.hash(model, transform, name, layerId, hidden, flip);
}

/// Decoded MagicaVoxel scene: models, palette, materials, layers, cameras,
/// custom chunks, and resolved placements.
final class VoxScene {
  /// Creates a decoded MagicaVoxel scene.
  VoxScene({
    required this.models,
    required this.palette,
    required this.placements,
    required this.hiddenObjectNames,
    required this.hasSceneGraph,
    List<VoxMaterial>? materials,
    this.indexMap,
    Map<int, VoxLayer> layers = const {},
    List<VoxCamera> cameras = const [],
    List<VoxCustomChunk> customChunks = const [],
    List<VoxSceneObject> objects = const [],
  }) : materials = _normalizeMaterials(materials),
       layers = Map<int, VoxLayer>.unmodifiable(layers),
       cameras = List<VoxCamera>.unmodifiable(cameras),
       customChunks = List<VoxCustomChunk>.unmodifiable(customChunks),
       objects = List<VoxSceneObject>.unmodifiable(objects);

  static final List<VoxMaterial> _defaultMaterials = List<VoxMaterial>.unmodifiable([
    for (var i = 0; i < 256; i++) VoxMaterial.diffuse(i),
  ]);

  static List<VoxMaterial> _normalizeMaterials(List<VoxMaterial>? materials) {
    if (materials == null) return _defaultMaterials;
    if (materials.length != 256) {
      throw ArgumentError.value(materials.length, 'materials', 'Expected 256 material entries.');
    }
    return List<VoxMaterial>.unmodifiable(materials);
  }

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

  /// 256-entry unmodifiable MagicaVoxel `MATL` material table indexed by palette slot (`0..255`).
  final List<VoxMaterial> materials;

  /// Optional 256-entry `IMAP` display palette permutation table.
  final Uint8List? indexMap;

  /// Unmodifiable map of parsed `LAYR` chunks keyed by layer ID.
  final Map<int, VoxLayer> layers;

  /// Unmodifiable list of parsed `rCAM` cameras.
  final List<VoxCamera> cameras;

  /// Unmodifiable list of passthrough/custom chunks preserved during read.
  final List<VoxCustomChunk> customChunks;

  /// Unmodifiable list of scene-graph objects (including hidden entries and `_flip`).
  final List<VoxSceneObject> objects;

  /// Returns payloads for all [customChunks] matching 4-char ASCII [id].
  Iterable<Uint8List> customChunksById(String id) => customChunks.where((c) => c.id == id).map((c) => c.content);

  /// Material descriptor for [paletteIndex] (`0..255`).
  VoxMaterial materialAt(int paletteIndex) => materials[paletteIndex & 0xFF];

  /// Maps palette [slot] (`0..255`) through [indexMap] when present.
  int displayPaletteIndex(int slot) => indexMap == null ? (slot & 0xFF) : indexMap![slot & 0xFF];

  /// Builds a [VoxelBlockTable] for palette indices `0..254` incorporating
  /// sRGB-to-linear conversion, material opacity, transparency, media solidity,
  /// and quantized light emission.
  VoxelBlockTable toBlockTable() {
    double srgbToLinear(int byte) {
      final c = byte / 255.0;
      return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
    }

    const empty = VoxelBlockDef(
      shape: VoxelShapeKind.cube,
      solid: false,
      opaque: false,
      r: 0,
      g: 0,
      b: 0,
      a: 0,
      emission: 0,
    );
    final defs = <VoxelBlockDef>[empty];
    for (var id = 1; id < VoxelBlockTable.maxDefinitions; id++) {
      final color = palette[id];
      final aByte = (color >>> 24) & 0xFF;
      if (aByte == 0) {
        defs.add(empty);
        continue;
      }
      final mat = materialAt(id);
      final combinedAlpha = ((aByte / 255.0) * mat.opacity).clamp(0.0, 1.0);
      final opaque = combinedAlpha >= 1.0 && !mat.isTransparent;
      final solid = combinedAlpha > 0.0 && mat.type != VoxMaterialType.media;
      final emission = combinedAlpha > 0.0 ? mat.lightEmission15 : 0;
      defs.add(
        VoxelBlockDef(
          shape: VoxelShapeKind.cube,
          solid: solid,
          opaque: opaque,
          r: srgbToLinear((color >>> 16) & 0xFF),
          g: srgbToLinear((color >>> 8) & 0xFF),
          b: srgbToLinear(color & 0xFF),
          a: combinedAlpha,
          emission: emission,
        ),
      );
    }
    return VoxelBlockTable(defs);
  }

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

/// Parses a MagicaVoxel file into models, palette, materials, layers, cameras,
/// custom chunks, and resolved scene placements.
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
  final layers = <int, VoxLayer>{};
  List<VoxMaterial>? materials;
  final cameras = <VoxCamera>[];
  final customChunks = <VoxCustomChunk>[];
  Uint8List? indexMap;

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
        case 'PACK':
          c.u32();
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
          final layerId = c.i32();
          final attrs = c.dictionary();
          if (c.position + 4 <= contentEnd) c.i32();
          final layer = VoxLayer.fromAttributes(layerId, attrs);
          layers[layerId] = layer;
          if (layer.hidden) hiddenLayers.add(layerId);
        case 'MATL':
          final rawId = c.i32();
          final attrs = c.dictionary();
          if (rawId < 0 || rawId > 256) {
            throw const FormatException('Invalid VOX material ID.');
          }
          final matId = rawId == 256 ? 0 : rawId;
          (materials ??= List<VoxMaterial>.of(VoxScene._defaultMaterials))[matId] = VoxMaterial.fromAttributes(
            matId,
            attrs,
          );
        case 'IMAP':
          c.require(256);
          indexMap = Uint8List.fromList(Uint8List.sublistView(bytes, c.position, c.position + 256));
        case 'rCAM':
          final camId = c.i32();
          final attrs = c.dictionary();
          cameras.add(VoxCamera.fromAttributes(camId, attrs));
        default:
          customChunks.add((
            id: id,
            content: Uint8List.fromList(Uint8List.sublistView(bytes, cursor.position, contentEnd)),
          ));
      }
      if (childrenLength != 0) ranges.add((contentEnd, chunkEnd));
      cursor.position = chunkEnd;
    }
  }
  if (models.isEmpty) throw const FormatException('VOX contains no models.');

  final placements = <VoxPlacement>[];
  final hiddenObjectNames = <String>[];
  final objects = <VoxSceneObject>[];
  if (nodes.isEmpty) {
    placements.add((model: 0, transform: const VoxTransform.identity(), name: null));
  } else {
    final referenced = {for (final node in nodes.values) ...node.children};
    final roots = nodes.keys.where((id) => !referenced.contains(id)).toList();
    final active = <int>{};
    final reached = <int>{};
    final stack = <({int id, VoxTransform transform, bool exit, bool hidden, String? name, int layerId})>[
      for (final id in roots)
        (id: id, transform: const VoxTransform.identity(), exit: false, hidden: false, name: null, layerId: -1),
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
      stack.add((
        id: visit.id,
        transform: visit.transform,
        exit: true,
        hidden: visit.hidden,
        name: null,
        layerId: visit.layerId,
      ));
      final effectiveLayerId = node.layer >= 0 ? node.layer : visit.layerId;
      final hidden = visit.hidden || node.hidden || hiddenLayers.contains(effectiveLayerId);
      final transform = hidden ? visit.transform : visit.transform.compose(node.transform);
      final name = node.name ?? visit.name;
      final model = node.model;
      if (model != null) {
        if (model < 0 || model >= models.length) {
          throw const FormatException('Missing VOX model.');
        }
        objects.add(
          VoxSceneObject(
            model: model,
            transform: transform,
            name: name,
            layerId: effectiveLayerId,
            hidden: hidden,
            flip: node.flip,
          ),
        );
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
        stack.add((
          id: child,
          transform: transform,
          exit: false,
          hidden: hidden,
          name: name,
          layerId: effectiveLayerId,
        ));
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
    materials: materials,
    indexMap: indexMap,
    layers: layers,
    cameras: cameras,
    customChunks: customChunks,
    objects: objects,
  );
}

/// Reads voxel data, palettes and static scene placements from MagicaVoxel
/// files into a [VoxelModel] with configurable [framing] and [preserveModelBounds].
VoxelModel readVox(
  Uint8List bytes, {
  VoxFraming framing = VoxFraming.editor,
  bool preserveModelBounds = false,
  void Function(List<ChunkKey>)? onChunkInsertionOrder,
}) {
  if (framing.padMinX < 0 ||
      framing.padMaxX < 0 ||
      framing.padMinY < 0 ||
      framing.padMaxY < 0 ||
      framing.padMinZ < 0 ||
      framing.padMaxZ < 0) {
    throw ArgumentError('VoxFraming padding values must be non-negative');
  }
  final scene = readVoxScene(bytes);
  var minX = 0, minY = 0, minZ = 0, maxX = 0, maxY = 0, maxZ = 0;
  var first = true;
  void walk(void Function(int x, int y, int z, int color) accept) {
    for (final placement in scene.placements) {
      scene.walkPlacement(placement, accept);
    }
  }

  if (preserveModelBounds && !scene.hasSceneGraph && scene.models.length == 1) {
    final part = scene.models.single;
    minX = 0;
    maxX = part.size.$1 - 1;
    minY = 0;
    maxY = part.size.$3 - 1;
    minZ = -(part.size.$2 - 1);
    maxZ = 0;
  } else {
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
  }
  final result = VoxelModel.fromIndexedVoxels(
    width: maxX - minX + 1 + framing.padMinX + framing.padMaxX,
    height: maxY - minY + 1 + framing.padMinY + framing.padMaxY,
    depth: maxZ - minZ + 1 + framing.padMinZ + framing.padMaxZ,
    palette: VoxelPalette(scene.palette),
    populate: (writer) {
      var hasVisibleBlocks = false;
      walk((x, y, z, index) {
        hasVisibleBlocks = true;
        writer.add(x - minX + framing.padMinX, y - minY + framing.padMinY, z - minZ + framing.padMinZ, index);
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
  }) : transform = transform ?? const VoxTransform.identity();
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
