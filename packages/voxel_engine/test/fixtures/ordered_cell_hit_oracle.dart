import 'dart:math' as math;

import 'package:vector_math/vector_math.dart' as vm;
import 'package:voxel_engine/core.dart';

/// Independent scalar grid traversal: one signed axis step per iteration.
/// Equal crossings visit Z, Y, then X, including cells touched only at an edge.
VoxelCell? orderedCellHit(
  VoxelModel model,
  vm.Vector3 origin,
  vm.Vector3 direction, {
  VoxelModel? overlay,
  double maxDistance = double.infinity,
}) {
  if (direction.x.abs() < 1e-12 && direction.y.abs() < 1e-12 && direction.z.abs() < 1e-12) {
    return null;
  }
  var enter = 0.0, exit = maxDistance;
  final sizes = [model.width, model.height, model.depth];
  for (var axis = 0; axis < 3; axis++) {
    if (direction[axis].abs() < 1e-12) {
      if (origin[axis] < 0 || origin[axis] >= sizes[axis]) return null;
      continue;
    }
    final a = -origin[axis] / direction[axis];
    final b = (sizes[axis] - origin[axis]) / direction[axis];
    enter = math.max(enter, math.min(a, b));
    exit = math.min(exit, math.max(a, b));
  }
  if (enter > exit || exit < 0) return null;
  final point = origin + direction * enter;
  final cell = [
    point.x.floor().clamp(0, model.width - 1),
    point.y.floor().clamp(0, model.height - 1),
    point.z.floor().clamp(0, model.depth - 1),
  ];
  final step = [for (var axis = 0; axis < 3; axis++) direction[axis] > 0 ? 1 : -1];
  final delta = [
    for (var axis = 0; axis < 3; axis++) direction[axis].abs() < 1e-12 ? double.infinity : 1 / direction[axis].abs(),
  ];
  final edge = [
    for (var axis = 0; axis < 3; axis++)
      direction[axis].abs() < 1e-12
          ? double.infinity
          : ((direction[axis] > 0 ? cell[axis] + 1 : cell[axis]) - point[axis]) / direction[axis],
  ];
  while (cell[0] >= 0 &&
      cell[0] < model.width &&
      cell[1] >= 0 &&
      cell[1] < model.height &&
      cell[2] >= 0 &&
      cell[2] < model.depth) {
    if (model.colorAt(cell[0], cell[1], cell[2]) != 0 || (overlay?.colorAt(cell[0], cell[1], cell[2]) ?? 0) != 0) {
      return (x: cell[0], y: cell[1], z: cell[2]);
    }
    final axis = edge[0] < edge[1] ? (edge[0] < edge[2] ? 0 : 2) : (edge[1] < edge[2] ? 1 : 2);
    if (edge[axis] > exit - enter) return null;
    cell[axis] += step[axis];
    edge[axis] += delta[axis];
  }
  return null;
}
