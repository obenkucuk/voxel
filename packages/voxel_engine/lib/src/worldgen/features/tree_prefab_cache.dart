import 'dart:math' as math;

import '../../codec/voxel_prefab.dart';
import '../core/world_math.dart';
import '../spec/world_gen_spec.dart';
import 'tree_canvas.dart';
import 'trees.dart';

/// Cached flood-fill-pruned [VoxelPrefab] tree archetype and its local horizontal
/// footprint relative to the stump `(0, 0, 0)`.
final class TreePrefabArchetype {
  /// Creates a cached tree archetype with its baked [prefab] and horizontal
  /// bounds `[minDx]..[maxDx]` and `[minDz]..[maxDz]`.
  const TreePrefabArchetype({
    required this.prefab,
    required this.minDx,
    required this.maxDx,
    required this.minDz,
    required this.maxDz,
  });

  /// Baked tree prefab with role indices (`roleLog`, `roleLeaves`, `roleVines`).
  final VoxelPrefab prefab;

  /// Minimum X offset from the stump in blocks.
  final int minDx;

  /// Maximum X offset from the stump in blocks.
  final int maxDx;

  /// Minimum Z offset from the stump in blocks.
  final int minDz;

  /// Maximum Z offset from the stump in blocks.
  final int maxDz;
}

/// Isolate-local lazy cache of pre-baked [VoxelPrefab] tree archetypes keyed by
/// `(TreeShape, height, variant)`, avoiding per-tree 3D flood-fills and
/// `TreeCanvas` buffer allocations during chunk generation.
final class TreePrefabCache {
  /// Prefab palette role index representing trunk and branch log blocks.
  static const int roleLog = 1;

  /// Prefab palette role index representing canopy leaf blocks.
  static const int roleLeaves = 2;

  /// Prefab palette role index representing hanging vine blocks.
  static const int roleVines = 3;

  /// Number of deterministic variants cached per `(TreeShape, height)` pair.
  static const int variantCount = 32;
  static const TreeBlocks _roleBlocks = TreeBlocks(log: roleLog, leaves: roleLeaves, vines: roleVines);

  final Map<int, TreePrefabArchetype> _cache = {};
  int _activeSalt = 0;

  late final TreeCanvas _baker = TreeCanvas(
    radius: 8,
    height: 40,
    isSoft: (id) => id == roleLeaves || id == roleVines,
    groundAt: (_, _) => -100,
    floorY: -200,
    hash: (x, y, z) => worldHash(_activeSalt, x, y, z),
  );

  /// Returns a deterministic cached tree archetype for `([shape], [tall], [hash])`.
  TreePrefabArchetype resolve(TreeShape shape, int tall, int hash) {
    final variant = hash & (variantCount - 1);
    final key = (shape.index << 14) | ((tall & 0xFF) << 5) | variant;
    return _cache[key] ??= _bake(shape, tall, variant);
  }

  TreePrefabArchetype _bake(TreeShape shape, int tall, int variant) {
    _activeSalt = (shape.index + 1) * 0x9E3779B1 ^ (tall * 0x85EBCA6B) ^ variant;
    final hsh = worldHash(_activeSalt, variant, tall, shape.index);
    _baker.begin(0, 0, 0);
    switch (shape) {
      case TreeShape.oak:
        Trees.oak(_baker, 0, 0, 0, tall, hsh, _roleBlocks);
      case TreeShape.bigOak:
        Trees.bigOak(_baker, 0, 0, 0, tall, hsh, _roleBlocks);
      case TreeShape.spruce:
        Trees.spruce(_baker, 0, 0, 0, tall, _roleBlocks);
      case TreeShape.willow:
        Trees.willow(_baker, 0, 0, 0, tall, hsh, _roleBlocks);
      case TreeShape.jungle:
        Trees.jungle(_baker, 0, 0, 0, tall, hsh, _roleBlocks);
      case TreeShape.palm:
        Trees.palm(_baker, 0, 0, 0, tall, hsh, _roleBlocks);
    }

    var minDx = 0;
    var maxDx = 0;
    var minDz = 0;
    var maxDz = 0;
    var maxDy = 0;
    final rawCells = <({int dx, int dy, int dz, int role})>[];
    _baker.collectConnected((dx, dy, dz, role) {
      if (dx < minDx) minDx = dx;
      if (dx > maxDx) maxDx = dx;
      if (dz < minDz) minDz = dz;
      if (dz > maxDz) maxDz = dz;
      if (dy > maxDy) maxDy = dy;
      rawCells.add((dx: dx, dy: dy, dz: dz, role: role));
    });

    final prefab = VoxelPrefab.fromCells(
      width: math.max(1, maxDx - minDx + 1),
      height: math.max(1, maxDy + 1),
      depth: math.max(1, maxDz - minDz + 1),
      anchorX: -minDx,
      anchorY: 0,
      anchorZ: -minDz,
      cells: [for (final c in rawCells) (x: c.dx - minDx, y: c.dy, z: c.dz - minDz, value: c.role)],
    );
    return TreePrefabArchetype(prefab: prefab, minDx: minDx, maxDx: maxDx, minDz: minDz, maxDz: maxDz);
  }
}
