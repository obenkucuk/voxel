import 'dart:collection';
import 'dart:math' as math;

import '../core/ivec3.dart';
import '../core/voxel_block_table.dart';

/// Mutable voxel world contract for simulation ticks such as [LiquidFlow].
abstract interface class VoxelEditor implements VoxelQuery {
  /// Writes block [id] at [cell], returning `true` if modified and `false` when unloaded.
  bool setBlock(IVec3 cell, int id);
}

/// Flow timing and horizontal spread distance for one liquid kind.
class LiquidRule {
  /// Creates a liquid flow rule with [flowingId], step [period] in seconds,
  /// and maximum horizontal [reach] in cells.
  const LiquidRule({required this.flowingId, required this.period, required this.reach});

  /// Block ID written when this liquid spreads into a new cell.
  final int flowingId;

  /// Time interval in seconds between simulation steps for this liquid kind.
  final double period;

  /// Maximum horizontal flow distance in cells from a source or waterfall.
  final int reach;
}

/// Reaction callback returning the block ID produced when two liquid kinds meet.
typedef LiquidContact = int? Function(int kind, bool source, int touching);

/// Edit-driven cellular liquid simulator over a [VoxelEditor].
///
/// Packs coordinates into Web-safe 50-bit integer keys (`±524,288` X/Z, `0..511` Y)
/// and swaps pre-allocated frontier sets across ticks to avoid per-step `IVec3`
/// and `Set` churn.
class LiquidFlow {
  /// Creates a liquid simulator using block [table], per-kind [rules], and an
  /// enterability predicate [canEnter].
  LiquidFlow({required this.table, required this.rules, required this.canEnter, this.contact, this.budget = 400})
    : _timers = List<double>.filled(rules.length, 0.0),
      _due = List<bool>.filled(rules.length, false);

  /// Sentinel distance value indicating a flowing cell has no known source.
  static const int unknown = 99;

  // Web-safe 50-bit cell packing: Y in 0..511 (9 bits), biased X & Z in 0..1048575 (20 bits each).
  static const int _biasXZ = 0x80000; // 524,288
  static const int _maskXZ = 0xFFFFF;
  static const int _maskY = 0x1FF;

  static int _pack(int x, int y, int z) =>
      ((x + _biasXZ) & _maskXZ) * 0x20000000 + ((z + _biasXZ) & _maskXZ) * 0x200 + (y & _maskY);

  static int _unpackX(int key) => (key ~/ 0x20000000) - _biasXZ;

  static int _unpackY(int key) => key & _maskY;

  static int _unpackZ(int key) => ((key ~/ 0x200) & _maskXZ) - _biasXZ;

  static const List<int> _dx6 = [1, -1, 0, 0, 0, 0];
  static const List<int> _dy6 = [0, 0, 1, -1, 0, 0];
  static const List<int> _dz6 = [0, 0, 0, 0, 1, -1];
  static const List<int> _dx4 = [1, -1, 0, 0];
  static const List<int> _dz4 = [0, 0, 1, -1];

  /// Block definition table used to inspect liquid kinds, sources, and solidity.
  final VoxelBlockTable table;

  /// Flow rules indexed by liquid kind.
  final List<LiquidRule> rules;

  /// Predicate returning whether flowing liquid may displace the given block ID.
  final bool Function(int id) canEnter;

  /// Optional reaction callback invoked when two distinct liquid kinds touch.
  final LiquidContact? contact;

  /// Maximum number of queued liquid cells processed per [tick] call.
  final int budget;

  /// Whether liquid simulation updates and [touch] enqueues are active.
  bool enabled = true;

  LinkedHashSet<int> _queue = LinkedHashSet<int>();
  LinkedHashSet<int> _nextQueue = LinkedHashSet<int>();
  final HashMap<int, int> _dist = HashMap<int, int>();
  final List<double> _timers;
  final List<bool> _due;

  /// Cumulative number of block modifications applied by this simulator.
  int get updates => _updates;
  int _updates = 0;

  /// Number of liquid cells currently queued for processing.
  int get pending => _queue.length;

  /// Returns the tracked flow distance from a source for [cell], or [fallback]
  /// if untracked.
  int distOf(IVec3 cell, [int fallback = 0]) => _dist[_pack(cell.x, cell.y, cell.z)] ?? fallback;

  /// Clears all queued frontier cells and tracked flow distances.
  void clear() {
    _queue.clear();
    _nextQueue.clear();
    _dist.clear();
  }

  /// Enqueues [cell] and adjacent liquid cells affected by a block change.
  void touch(VoxelQuery world, IVec3 cell, int old, int id) {
    if (!enabled) return;
    final key = _pack(cell.x, cell.y, cell.z);
    if (table.isLiquid(id)) {
      _queue.add(key);
    } else if (table.isLiquid(old)) {
      _dist.remove(key);
    }
    for (var i = 0; i < 6; i++) {
      final nx = cell.x + _dx6[i];
      final ny = cell.y + _dy6[i];
      final nz = cell.z + _dz6[i];
      if (table.isLiquid(world.getBlockXYZ(nx, ny, nz))) _queue.add(_pack(nx, ny, nz));
    }
  }

  /// Advances active liquid cells by [dt] seconds within [budget].
  void tick(VoxelEditor world, double dt) {
    if (!enabled) return;
    if (_queue.isEmpty) {
      _timers.fillRange(0, _timers.length, 0.0);
      return;
    }
    var any = false;
    for (var k = 0; k < rules.length; k++) {
      _timers[k] += dt;
      if (_timers[k] >= rules[k].period) {
        _timers[k] = 0.0;
        _due[k] = true;
        any = true;
      } else {
        _due[k] = false;
      }
    }
    if (!any) return;

    // Swap active queue with cleared spare set to enqueue next step in place.
    final batch = _queue;
    _queue = _nextQueue;
    _nextQueue = batch;
    var visited = 0;
    for (final key in batch) {
      final x = _unpackX(key);
      final y = _unpackY(key);
      final z = _unpackZ(key);
      final id = world.getBlockXYZ(x, y, z);
      final kind = table.liquidKind(id);
      if (kind == VoxelBlockDef.noLiquid) continue;
      if (!_due[kind] || visited >= budget) {
        _queue.add(key);
        continue;
      }
      visited += 1;
      _step(world, key, x, y, z, id, kind);
    }
    batch.clear();
  }

  int _distOf(int key, int id) => table.isLiquidSource(id) ? 0 : (_dist[key] ?? unknown);

  void _step(VoxelEditor world, int key, int x, int y, int z, int id, int kind) {
    final react = contact;
    if (react != null) {
      for (var i = 0; i < 6; i++) {
        final other = table.liquidKind(world.getBlockXYZ(x + _dx6[i], y + _dy6[i], z + _dz6[i]));
        if (other == VoxelBlockDef.noLiquid || other == kind) continue;
        final into = react(kind, table.isLiquidSource(id), other);
        if (into != null) {
          _set(world, IVec3(x, y, z), into);
          return;
        }
      }
    }
    final rule = rules[kind];
    var dist = _distOf(key, id);
    if (!table.isLiquidSource(id)) {
      var fed = unknown;
      if (table.liquidKind(world.getBlockXYZ(x, y + 1, z)) == kind) {
        fed = 0;
      } else {
        for (var i = 0; i < 4; i++) {
          final nx = x + _dx4[i];
          final nz = z + _dz4[i];
          final nid = world.getBlockXYZ(nx, y, nz);
          if (table.liquidKind(nid) == kind) {
            fed = math.min(fed, _distOf(_pack(nx, y, nz), nid) + 1);
          }
        }
      }
      if (fed > rule.reach || fed > dist) fed = unknown;
      if (fed == unknown) {
        _dist.remove(key);
        _set(world, IVec3(x, y, z), VoxelBlockTable.air);
        return;
      }
      if (fed != dist) {
        _dist[key] = fed;
        dist = fed;
        for (var i = 0; i < 4; i++) {
          final nx = x + _dx4[i];
          final nz = z + _dz4[i];
          if (table.liquidKind(world.getBlockXYZ(nx, y, nz)) == kind) _queue.add(_pack(nx, y, nz));
        }
      }
    }
    final belowY = y - 1;
    final belowId = world.getBlockXYZ(x, belowY, z);
    if (_enters(belowId)) {
      _dist[_pack(x, belowY, z)] = 0;
      _set(world, IVec3(x, belowY, z), rule.flowingId);
      return;
    }
    if (!(table.isSolid(belowId) || table.isLiquidSource(belowId))) return;
    if (dist >= rule.reach) return;
    for (var i = 0; i < 4; i++) {
      final nx = x + _dx4[i];
      final nz = z + _dz4[i];
      final nid = world.getBlockXYZ(nx, y, nz);
      final nKey = _pack(nx, y, nz);
      if (_enters(nid)) {
        _dist[nKey] = dist + 1;
        _set(world, IVec3(nx, y, nz), rule.flowingId);
      } else if (table.liquidKind(nid) == kind && !table.isLiquidSource(nid) && _distOf(nKey, nid) > dist + 1) {
        _dist[nKey] = dist + 1;
        _queue.add(nKey);
      }
    }
  }

  bool _enters(int id) => canEnter(id) && !table.isLiquid(id);

  void _set(VoxelEditor world, IVec3 b, int id) {
    if (world.setBlock(b, id)) _updates += 1;
  }
}
