/// Spatial queries, raycasting, frustum culling, and swept-AABB collision.
///
/// Raycasting entry points by responsibility:
/// - **Grid DDA (`VoxelGridReader`):** `raycastVoxels` (`src/spatial/voxel_raycast.dart`)
/// - **Batch orthographic visibility:** `ParallelOrderedRaycaster` (`src/spatial/parallel_ordered_raycaster.dart`)
/// - **Rounded/beveled voxel shapes:** `raycastVoxelShape` (`src/spatial/voxel_shape_raycast.dart`) + `VoxelRayIndex` (`src/spatial/voxel_ray_index.dart`)
/// - **Analytical blocker BVH:** `VoxelShapeBvh` (`src/spatial/voxel_shape_bvh.dart`)
/// - **Terrain block-table DDA (`VoxelQuery`):** `raycastBlocks` (`src/spatial/block_raycast.dart`) + `Reach` (`src/spatial/reach.dart`)
library;

// Grid & batch raycasting
export 'src/spatial/parallel_ordered_raycaster.dart';
export 'src/spatial/voxel_raycast.dart';

// Rounded shape raycasting & spatial acceleration
export 'src/spatial/voxel_ray_index.dart';
export 'src/spatial/voxel_shape_bvh.dart';
export 'src/spatial/voxel_shape_raycast.dart';

// Terrain block-table raycasting & reach
export 'src/spatial/block_raycast.dart';
export 'src/spatial/reach.dart';

// Frustum culling & swept-AABB physics
export 'src/spatial/voxel_body.dart';
export 'src/spatial/voxel_frustum.dart';
