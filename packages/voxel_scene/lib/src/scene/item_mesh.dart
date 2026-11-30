import 'package:flutter_scene/scene.dart';
import 'package:voxel_engine/core.dart';

import 'voxel_model_mesh.dart';

/// The mesh of one [VoxelBoxMeshSource], built the first time it is drawn ([ItemMesh.of]).
/// Everything that draws the model — the hand, a body holding it, every drop
/// of it on the ground — hangs its own [node] on the one geometry and the
/// shared [VoxelModelMesh.material], so flutter_scene draws them once a pass,
/// instanced, instead of once each.
class ItemMesh {
  ItemMesh._(this.model);

  /// The mesh of [model]: the same object for every call with it.
  factory ItemMesh.of(VoxelBoxMeshSource model) => _built[model] ??= ItemMesh._(model);

  static final Map<VoxelBoxMeshSource, ItemMesh> _built = {};

  /// What it draws.
  final VoxelBoxMeshSource model;

  /// The geometry, one for everything drawing [model].
  late final MeshGeometry geometry = VoxelModelMesh.geometry(model.voxels, model.scale, model.origin)!;

  /// A new node drawing the model, standing on its grip.
  Node node() => Node(mesh: Mesh(geometry, VoxelModelMesh.material()));
}
