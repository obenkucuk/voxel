import 'dart:collection';
import 'dart:typed_data';

import 'package:collection/collection.dart';

import '../codec/edit_delta_codec.dart';
import '../core/chunk_size.dart';
import '../core/ivec3.dart';
import '../core/voxel_block_table.dart';
import '../core/voxel_coords.dart';
import '../meshing/terrain_quad_record.dart';

/// Exception thrown by [ChunkJobs] when a queued job is intentionally dropped
/// (e.g. pool disposal). [ChunkStreamer.update] ignores cancellations while
/// rethrowing real worker errors.
class ChunkJobCancelled implements Exception {
  /// Creates a cancellation exception with a diagnostic [message].
  const ChunkJobCancelled(this.message);

  /// Human-readable reason the chunk job was cancelled.
  final String message;

  @override
  String toString() => 'ChunkJobCancelled: $message';
}

/// Async generation and meshing backend consumed by [ChunkStreamer].
abstract interface class ChunkJobs {
  /// Generates `[ChunkSize.volume]` block IDs for chunk `([cx], [cz])` in [dimension].
  Future<Uint8List> generate(int cx, int cz, [int dimension = 0]);

  /// Builds packed 12-byte quad streams and light/visibility volumes for `([cx], [cz])`.
  Future<ChunkMeshResult> mesh(int cx, int cz, List<Uint8List?> ring);
}

/// Optional [ChunkJobs] capability accepting per-column monotonic revisions
/// so stateful worker pools can skip transferring unchanged 32 KB neighbours.
abstract interface class RevisionAwareChunkJobs implements ChunkJobs {
  /// Builds packed quad streams and lighting for `([cx], [cz])` using [ring]
  /// and its corresponding monotonic [ringRevisions].
  Future<TerrainChunkMesh> meshWithRevisions(int cx, int cz, List<Uint8List?> ring, List<int> ringRevisions);
}

/// Destination for completed chunk meshes streamed around a focus point.
abstract interface class ChunkMeshSink {
  /// Applies the completed mesh [result] for the chunk at [pos].
  void apply(ChunkPos pos, ChunkMeshResult result);

  /// Removes any previously applied mesh for the chunk at [pos].
  void remove(ChunkPos pos);
}

/// Manages the active chunk window, async generation/meshing dispatch,
/// edit deltas across dimensions, per-column revisions, and per-frame budget
/// commits to [sink].
///
/// Implements [VoxelQuery] directly so streamed worlds plug into unified
/// raycasting and physics without wrapper adapters.
final class ChunkStreamer implements VoxelQuery {
  /// Creates a chunk streamer using block metadata from [table], committing
  /// meshes to [sink], and loading chunks within [loadRadius].
  ChunkStreamer({required this.table, required this.sink, this.loadRadius = 8}) : unloadRadius = loadRadius + 2;

  /// Microseconds [update] spends landing finished meshes per frame.
  static const int frameBudgetUsec = 7000;

  /// Canonical 3×3 neighbour offsets expected by meshers (`ring[0]` = center).
  static const List<ChunkPos> ring = [
    (x: 0, z: 0),
    (x: -1, z: 0),
    (x: 1, z: 0),
    (x: 0, z: -1),
    (x: 0, z: 1),
    (x: -1, z: -1),
    (x: 1, z: -1),
    (x: -1, z: 1),
    (x: 1, z: 1),
  ];

  /// Returns the chunk coordinates containing world block position [b].
  static ChunkPos chunkOf(IVec3 b) => chunkOfXZ(b.x, b.z);

  /// Returns the chunk coordinates containing world block coordinates `([x], [z])`.
  static ChunkPos chunkOfXZ(int x, int z) => (x: x >> ChunkSize.shiftX, z: z >> ChunkSize.shiftZ);

  /// Web-safe 52-bit packed chunk column key supporting `±33,554,432` chunks per axis.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  static int keyOf(int cx, int cz) => PackedChunkPos.fromCoords(cx, cz).raw;

  @override
  final VoxelBlockTable table;

  /// Sink that receives completed chunk meshes and unload notifications.
  final ChunkMeshSink sink;

  /// Radius in chunks around the focus point that are generated and meshed.
  int loadRadius;

  /// Radius in chunks beyond which meshed chunks are unloaded.
  int unloadRadius;

  /// Maximum number of generation and meshing jobs kept in flight concurrently.
  int maxInflight = 24;

  /// Active async generation and meshing backend, or `null` when paused.
  ChunkJobs? jobs;

  /// Unmodifiable view of currently loaded chunk block volumes by position.
  late final Map<ChunkPos, Uint8List> chunks = UnmodifiableMapView(_chunks);

  final Map<ChunkPos, Uint8List> _chunks = {};
  final HashMap<int, Uint8List> _chunksByKey = HashMap();
  final HashMap<int, int> _revisions = HashMap();
  int _nextRevision = 1;

  /// Total number of chunk meshes applied to [sink].
  int get chunksBuilt => _chunksBuilt;

  /// Cumulative number of quad faces emitted across applied meshes.
  int get facesEmitted => _facesEmitted;

  /// Cumulative meshing time in milliseconds across applied meshes.
  double get meshMsTotal => _meshMsTotal;

  /// Total number of remeshes queued due to block edits.
  int get remeshesQueued => _remeshesQueued;

  int _chunksBuilt = 0;
  int _facesEmitted = 0;
  double _meshMsTotal = 0.0;
  int _remeshesQueued = 0;

  final Set<ChunkPos> _meshed = {};
  final QueueList<ChunkPos> _pending = QueueList();
  final Set<ChunkPos> _pendingSet = {};
  ChunkPos _center = (x: 999999, z: 999999);

  final HashMap<int, Uint8List> _packedLight = HashMap();
  final Map<ChunkPos, int> _aoVerts = {};

  /// Currently active world dimension index.
  int dimension = 0;
  final EditsByDimension _editsByDimension = {};
  Map<ChunkPos, Map<int, int>> _edits = {};
  int _genEpoch = 0;

  final Set<ChunkPos> _genInflight = {};
  final Set<ChunkPos> _meshInflight = {};
  final Map<ChunkPos, ChunkMeshResult> _surfaceReady = {};
  final Set<ChunkPos> _remeshAgain = {};
  (Object, StackTrace)? _jobError;

  /// Whether there are no pending, in-flight, or unapplied chunk jobs.
  bool get isIdle => _pendingSet.isEmpty && _genInflight.isEmpty && _meshInflight.isEmpty && _surfaceReady.isEmpty;

  /// Number of chunk block volumes currently loaded in memory.
  int get loadedChunkCount => _chunks.length;

  /// Number of chunks queued for meshing or remeshing.
  int get pendingCount => _pendingSet.length;

  /// Number of chunks currently meshed and submitted to [sink].
  int get meshCount => _meshed.length;

  /// Latest column revision (monotonically increased on generation and edits).
  int revisionOf(int cx, int cz) => _revisions[keyOf(cx, cz)] ?? 0;

  /// Returns the cached sky and block light levels at world block position [b].
  CellLight lightAt(IVec3 b) {
    if (b.y < 0 || b.y >= ChunkSize.sizeY) return (sky: 15, block: 0);
    final key = keyOf(b.x >> ChunkSize.shiftX, b.z >> ChunkSize.shiftZ);
    final packed = _packedLight[key];
    if (packed == null) return (sky: 15, block: 0);
    final p = packed[ChunkSize.index(b.x & ChunkSize.maskX, b.y, b.z & ChunkSize.maskZ)];
    return (sky: p >>> 4, block: p & 0x0F);
  }

  /// Returns the ambient-occlusion vertex count recorded for the chunk at [pos].
  int aoVertsOf(ChunkPos pos) => _aoVerts[pos] ?? 0;

  /// Stores light volumes and timing statistics from [surface] for [pos].
  void storeLight(ChunkPos pos, ChunkMeshResult surface) {
    _meshMsTotal += surface.ms;
    final key = keyOf(pos.x, pos.z);
    final sky = surface.sky;
    final block = surface.block;
    final packed = _packedLight[key] ?? Uint8List(ChunkSize.volume);
    for (var i = 0; i < ChunkSize.volume; i++) {
      packed[i] = ((sky[i] & 0x0F) << 4) | (block[i] & 0x0F);
    }
    _packedLight[key] = packed;
    _aoVerts[pos] = surface.aoVerts;
  }

  /// Recenters the streaming window on [centre] if it has moved.
  void updateAround(ChunkPos centre) {
    if (centre == _center) return;
    _center = centre;
    _refreshWindow();
  }

  /// Invalidates the cached focus point so the next [updateAround] rebuilds the window.
  void refresh() => _center = (x: 999999, z: 999999);

  /// Immediately unloads meshed chunks outside [loadRadius] and drops distant volumes.
  void trimWindow() {
    List<ChunkPos>? toUnload;
    for (final pos in _meshed) {
      if ((pos.x - _center.x).abs() > loadRadius || (pos.z - _center.z).abs() > loadRadius) {
        (toUnload ??= <ChunkPos>[]).add(pos);
      }
    }
    if (toUnload != null) {
      for (final pos in toUnload) {
        _unload(pos);
      }
    }
    List<ChunkPos>? toDrop;
    for (final pos in _chunks.keys) {
      if ((pos.x - _center.x).abs() > loadRadius + 1 || (pos.z - _center.z).abs() > loadRadius + 1) {
        (toDrop ??= <ChunkPos>[]).add(pos);
      }
    }
    if (toDrop != null) {
      for (final pos in toDrop) {
        _dropChunk(pos);
      }
    }
  }

  void _refreshWindow() {
    final remeshes = [
      for (final p in _pending)
        if (_pendingSet.contains(p) &&
            _meshed.contains(p) &&
            (p.x - _center.x).abs() <= unloadRadius &&
            (p.z - _center.z).abs() <= unloadRadius)
          p,
    ];
    _pending.clear();
    _pendingSet.clear();
    for (var dz = -loadRadius; dz <= loadRadius; dz++) {
      for (var dx = -loadRadius; dx <= loadRadius; dx++) {
        final pos = (x: _center.x + dx, z: _center.z + dz);
        if (!_meshed.contains(pos) && _pendingSet.add(pos)) _pending.add(pos);
      }
    }
    int d2(ChunkPos p) => (p.x - _center.x) * (p.x - _center.x) + (p.z - _center.z) * (p.z - _center.z);
    _pending.sort((a, b) => d2(a).compareTo(d2(b)));
    for (var i = remeshes.length - 1; i >= 0; i--) {
      final p = remeshes[i];
      if (_pendingSet.add(p)) _pending.addFirst(p);
    }
    List<ChunkPos>? toUnload;
    for (final pos in _meshed) {
      if ((pos.x - _center.x).abs() > unloadRadius || (pos.z - _center.z).abs() > unloadRadius) {
        (toUnload ??= <ChunkPos>[]).add(pos);
      }
    }
    if (toUnload != null) {
      for (final pos in toUnload) {
        _unload(pos);
      }
    }
    List<ChunkPos>? toDrop;
    for (final pos in _chunks.keys) {
      if ((pos.x - _center.x).abs() > unloadRadius + 1 || (pos.z - _center.z).abs() > unloadRadius + 1) {
        (toDrop ??= <ChunkPos>[]).add(pos);
      }
    }
    if (toDrop != null) {
      for (final pos in toDrop) {
        _dropChunk(pos);
      }
    }
  }

  /// Applies ready meshes within [frameBudgetUsec] and dispatches new jobs.
  ///
  /// Rethrows the first non-cancellation worker error observed since the
  /// previous call.
  void update() {
    final failed = _jobError;
    if (failed != null) {
      _jobError = null;
      Error.throwWithStackTrace(failed.$1, failed.$2);
    }
    final sw = Stopwatch()..start();
    List<ChunkPos>? applied;
    for (final e in _surfaceReady.entries) {
      if (_chunks.containsKey(e.key)) _apply(e.key, e.value);
      (applied ??= <ChunkPos>[]).add(e.key);
      if (sw.elapsedMicroseconds >= frameBudgetUsec) break;
    }
    if (applied != null) {
      for (final pos in applied) {
        _surfaceReady.remove(pos);
        if (!_remeshAgain.remove(pos)) {
          // O(1) lazy deletion; stale queue entries are skipped/trimmed in _dispatch().
          _pendingSet.remove(pos);
        }
      }
    }
    _dispatch();
  }

  void _dispatch() {
    final j = jobs;
    if (j == null) return;
    while (_pending.isNotEmpty && !_pendingSet.contains(_pending.first)) {
      _pending.removeFirst();
    }
    if (_pendingSet.isEmpty) {
      _pending.clear();
      return;
    }
    final len = _pending.length;
    for (var i = 0; i < len; i++) {
      if (_genInflight.length + _meshInflight.length >= maxInflight) return;
      final pos = _pending[i];
      if (!_pendingSet.contains(pos)) continue;
      if (_meshInflight.contains(pos) || _surfaceReady.containsKey(pos)) continue;
      var ringReady = true;
      for (final o in ring) {
        final n = (x: pos.x + o.x, z: pos.z + o.z);
        if (_chunks.containsKey(n)) continue;
        ringReady = false;
        if (!_genInflight.contains(n)) {
          _genInflight.add(n);
          final epoch = _genEpoch;
          j
              .generate(n.x, n.z, dimension)
              .then((blocks) {
                if (epoch != _genEpoch) return;
                _genInflight.remove(n);
                if (jobs != j) return;
                _applyEdits(n, blocks);
                _putChunk(n, blocks);
                _meshAround(n, j);
              })
              .catchError((Object e, StackTrace st) {
                if (epoch == _genEpoch) _genInflight.remove(n);
                _jobFailed(e, st);
              });
        }
      }
      if (ringReady) _dispatchMesh(pos, j);
    }
  }

  void _meshAround(ChunkPos landed, ChunkJobs j) {
    for (final o in ring) {
      if (_genInflight.length + _meshInflight.length >= maxInflight) return;
      final pos = (x: landed.x - o.x, z: landed.z - o.z);
      if (_meshInflight.contains(pos) || _surfaceReady.containsKey(pos) || !_pendingSet.contains(pos)) continue;
      if (ring.every((r) => _chunks.containsKey((x: pos.x + r.x, z: pos.z + r.z)))) {
        _dispatchMesh(pos, j);
      }
    }
  }

  void _dispatchMesh(ChunkPos pos, ChunkJobs j) {
    _meshInflight.add(pos);
    final vols = List<Uint8List?>.filled(9, null);
    final revs = List<int>.filled(9, 0);
    for (var i = 0; i < 9; i++) {
      final n = (x: pos.x + ring[i].x, z: pos.z + ring[i].z);
      final k = keyOf(n.x, n.z);
      vols[i] = _chunksByKey[k];
      revs[i] = vols[i] != null ? (_revisions[k] ?? 1) : 0;
    }
    final epoch = _genEpoch;
    final future = switch (j) {
      final RevisionAwareChunkJobs revJobs => revJobs.meshWithRevisions(pos.x, pos.z, vols, revs),
      _ => j.mesh(pos.x, pos.z, vols),
    };
    future
        .then((surface) {
          if (epoch != _genEpoch) return;
          _meshInflight.remove(pos);
          if (jobs != j) return;
          _surfaceReady[pos] = surface;
        })
        .catchError((Object e, StackTrace st) {
          if (epoch == _genEpoch) _meshInflight.remove(pos);
          _jobFailed(e, st);
        });
  }

  void _jobFailed(Object e, StackTrace st) {
    if (e is ChunkJobCancelled) return;
    _jobError ??= (e, st);
  }

  void _apply(ChunkPos pos, ChunkMeshResult surface) {
    _chunksBuilt += 1;
    _facesEmitted += surface.faces;
    storeLight(pos, surface);
    sink.apply(pos, surface);
    _meshed.add(pos);
  }

  void _unload(ChunkPos pos) {
    if (_meshed.remove(pos)) sink.remove(pos);
    _packedLight.remove(keyOf(pos.x, pos.z));
    _aoVerts.remove(pos);
  }

  void _putChunk(ChunkPos pos, Uint8List blocks) {
    final k = keyOf(pos.x, pos.z);
    _chunks[pos] = blocks;
    _chunksByKey[k] = blocks;
    _revisions[k] = _nextRevision++;
  }

  void _dropChunk(ChunkPos pos) {
    final k = keyOf(pos.x, pos.z);
    _chunks.remove(pos);
    _chunksByKey.remove(k);
    _revisions.remove(k);
  }

  void _applyEdits(ChunkPos pos, Uint8List blocks) {
    final edits = _edits[pos];
    if (edits == null) return;
    for (final e in edits.entries) {
      blocks[e.key] = e.value;
    }
  }

  @override
  int getBlockXYZ(int x, int y, int z) {
    if (y < 0 || y >= ChunkSize.sizeY) return VoxelBlockTable.air;
    final blocks = _chunksByKey[keyOf(x >> ChunkSize.shiftX, z >> ChunkSize.shiftZ)];
    if (blocks == null) return VoxelBlockTable.air;
    return blocks[ChunkSize.index(x & ChunkSize.maskX, y, z & ChunkSize.maskZ)];
  }

  /// Returns the loaded chunk volume containing world coordinates `([x], [z])`,
  /// or `null` if that chunk is not loaded.
  Uint8List? chunkAtXZ(int x, int z) => _chunksByKey[keyOf(x >> ChunkSize.shiftX, z >> ChunkSize.shiftZ)];

  /// Sets the block at world position [b] to [id], records the edit, and queues
  /// affected chunks for remeshing.
  ///
  /// Returns `true` if the block changed, or `false` if [b] is out of bounds,
  /// unloaded, or already set to [id].
  bool setBlock(IVec3 b, int id) {
    if (b.y < 1 || b.y >= ChunkSize.sizeY) return false;
    final pos = chunkOf(b);
    final key = keyOf(pos.x, pos.z);
    final blocks = _chunksByKey[key];
    if (blocks == null) return false;
    final lx = b.x - pos.x * ChunkSize.sizeX;
    final lz = b.z - pos.z * ChunkSize.sizeZ;
    final i = ChunkSize.index(lx, b.y, lz);
    final old = blocks[i];
    if (old == id) return false;
    blocks[i] = id;
    _revisions[key] = _nextRevision++;
    (_edits[pos] ??= {})[i] = id;
    _queueRemesh(pos);
    if (table.isOpaque(old) || table.isOpaque(id) || table.emissionOf(old) > 0 || table.emissionOf(id) > 0) {
      for (final o in ring) {
        if (o.x != 0 || o.z != 0) _queueRemesh((x: pos.x + o.x, z: pos.z + o.z));
      }
    } else {
      final dx = lx == 0 ? -1 : (lx == ChunkSize.sizeX - 1 ? 1 : 0);
      final dz = lz == 0 ? -1 : (lz == ChunkSize.sizeZ - 1 ? 1 : 0);
      if (dx != 0) _queueRemesh((x: pos.x + dx, z: pos.z));
      if (dz != 0) _queueRemesh((x: pos.x, z: pos.z + dz));
      if (dx != 0 && dz != 0) _queueRemesh((x: pos.x + dx, z: pos.z + dz));
    }
    return true;
  }

  /// Records a block edit at world position [b] to [id], applying it live if
  /// the chunk is loaded or deferring it until generation.
  void storeEdit(IVec3 b, int id) {
    if (b.y < 1 || b.y >= ChunkSize.sizeY) return;
    final pos = chunkOf(b);
    if (_chunks.containsKey(pos)) {
      setBlock(b, id);
      return;
    }
    (_edits[pos] ??= {})[ChunkSize.index(b.x - pos.x * ChunkSize.sizeX, b.y, b.z - pos.z * ChunkSize.sizeZ)] = id;
  }

  /// Inserts a pre-built chunk volume [blocks] at [pos] and overlays any stored
  /// edits for that chunk.
  void putChunk(ChunkPos pos, Uint8List blocks) {
    assert(blocks.length == ChunkSize.volume, 'a chunk volume is ${ChunkSize.volume} bytes, got ${blocks.length}');
    _applyEdits(pos, blocks);
    _putChunk(pos, blocks);
  }

  void _queueRemesh(ChunkPos pos) {
    if (!_chunks.containsKey(pos) || !_meshed.contains(pos)) return;
    if (_meshInflight.contains(pos) || _surfaceReady.containsKey(pos)) _remeshAgain.add(pos);
    if (_pendingSet.add(pos)) {
      _pending.addFirst(pos);
      _remeshesQueued += 1;
    }
  }

  /// Unloads all meshed chunks and clears loaded volumes, lighting, and queues
  /// while preserving recorded edits.
  void reset() {
    for (final pos in _meshed) {
      sink.remove(pos);
    }
    _meshed.clear();
    _packedLight.clear();
    _aoVerts.clear();
    _remeshAgain.clear();
    _chunks.clear();
    _chunksByKey.clear();
    _revisions.clear();
    _pending.clear();
    _pendingSet.clear();
    _surfaceReady.clear();
    _center = (x: 999999, z: 999999);
  }

  /// Switches the active [dimension] to [d], preserving per-dimension edits and
  /// resetting loaded chunks and in-flight jobs.
  void switchDimension(int d) {
    if (d == dimension) return;
    _editsByDimension[dimension] = _edits;
    _edits = _editsByDimension[d] ?? {};
    _editsByDimension[d] = _edits;
    dimension = d;
    _genEpoch += 1;
    _genInflight.clear();
    _meshInflight.clear();
    reset();
  }

  /// Returns the total number of recorded block edits in dimension [d].
  int editCountIn(int d) {
    final edits = d == dimension ? _edits : (_editsByDimension[d] ?? const {});
    return edits.values.fold(0, (a, e) => a + e.length);
  }

  /// Total number of recorded block edits in the active [dimension].
  int get editCount => _edits.values.fold(0, (a, e) => a + e.length);

  /// Records a block edit at world position [b] to [id] in inactive dimension [d].
  ///
  /// Throws an [ArgumentError] if [d] matches the active [dimension].
  void storeEditElsewhere(int d, IVec3 b, int id) {
    if (d == dimension) throw ArgumentError.value(d, 'd', 'the live dimension edits through setBlock');
    final edits = _editsByDimension[d] ??= {};
    final pos = chunkOf(b);
    (edits[pos] ??= {})[ChunkSize.index(b.x - pos.x * ChunkSize.sizeX, b.y, b.z - pos.z * ChunkSize.sizeZ)] = id;
  }

  /// Recorded block edits grouped by dimension and chunk position.
  EditsByDimension get editsByDimension {
    _editsByDimension[dimension] = _edits;
    return _editsByDimension;
  }

  /// Replaces all stored per-dimension edits with [all].
  void replaceEdits(EditsByDimension all) {
    _editsByDimension
      ..clear()
      ..addAll(all);
    _edits = _editsByDimension[dimension] ?? {};
    _editsByDimension[dimension] = _edits;
  }
}
