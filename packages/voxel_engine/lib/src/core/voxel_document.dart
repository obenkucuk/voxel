import 'dart:async';
import 'dart:collection';

import 'package:collection/collection.dart';
import 'package:listen/listen.dart';

import 'voxel_coords.dart';
import 'voxel_model.dart';

/// Publishes one bounded edit transaction, without cloning the world.
class VoxelDocument extends ChangeNotifier {
  /// Creates a reactive document wrapping [model].
  VoxelDocument(this.model);

  /// Underlying mutable voxel model owned by this document.
  final VoxelModel model;

  /// Most recent non-empty [VoxelChange] published to listeners.
  VoxelChange lastChange = const VoxelChange();
  int _bulkEpoch = 0;
  Timer? _maintenance;
  bool _disposed = false;
  final _compactQueue = QueueList<ChunkKey>();
  final HashSet<ChunkKey> _queued = HashSet();

  /// Publishes [change], schedules idle chunk compaction, and notifies listeners.
  void apply(VoxelChange change) {
    if (_disposed || change.isEmpty) return;
    lastChange = change;
    if (change.reset) {
      _compactQueue.clear();
      _queued.clear();
    } else {
      for (final key in change.chunks) {
        if (_queued.add(key)) _compactQueue.addLast(key);
      }
    }
    _maintenance?.cancel();
    _maintenance = _compactQueue.isEmpty ? null : Timer(const Duration(milliseconds: 300), _compactIdle);
    notifyListeners();
  }

  void _compactIdle() {
    if (_disposed) return;
    final clock = Stopwatch()..start();
    while (_compactQueue.isNotEmpty) {
      final key = _compactQueue.removeFirst();
      _queued.remove(key);
      model.compactChunk(key);
      // Yield between chunks, avoiding a full-world scan after each stroke.
      if (clock.elapsedMicroseconds >= 1500) break;
    }
    _maintenance = _compactQueue.isEmpty ? null : Timer(const Duration(milliseconds: 16), _compactIdle);
  }

  /// Paints [cells] with [color] and publishes the resulting change.
  void paint(Iterable<VoxelCell> cells, int color) {
    _bulkEpoch++;
    apply(model.paint(cells, color));
  }

  /// Resizes [model] to `[width] × [height] × [depth]` and publishes the reset.
  void resize({required int width, required int height, required int depth}) {
    _bulkEpoch++;
    apply(model.resize(width: width, height: height, depth: depth));
  }

  /// Clears all voxels from [model] and publishes the reset.
  void clear() {
    _bulkEpoch++;
    apply(model.clear());
  }

  /// Asynchronously fills horizontal [layer] with [color] in chunk-row slices.
  Future<void> fillLayer(int layer, int color) async {
    final epoch = ++_bulkEpoch;
    // Bound synchronous bulk-edit work; a new edit/resize cancels the rest.
    for (var z = 0; z < model.depth; z += 16) {
      if (epoch != _bulkEpoch) return;
      apply(model.fillLayerRows(layer, color, z, z + 16));
      await Future<void>.delayed(Duration.zero);
    }
  }

  @override
  void dispose() {
    _bulkEpoch++;
    _disposed = true;
    _maintenance?.cancel();
    _compactQueue.clear();
    _queued.clear();
    super.dispose();
  }
}
