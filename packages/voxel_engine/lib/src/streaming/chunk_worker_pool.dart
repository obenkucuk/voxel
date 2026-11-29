import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import '../core/voxel_block_table.dart';
import '../meshing/terrain_chunk_mesher.dart';
import '../meshing/terrain_quad_record.dart';
import 'chunk_streamer.dart';

/// Stateless per-column terrain generator running on worker isolates.
abstract interface class ChunkGenerator {
  Uint8List generateIn(int cx, int cz, int dimension);
}

typedef ChunkGeneratorFactory = ChunkGenerator Function();

/// Isolate-sendable startup config for [ChunkWorkerPool].
class ChunkWorkerConfig {
  ChunkWorkerConfig({required this.generator, required this.table, this.lighting = true});

  final ChunkGeneratorFactory generator;
  final VoxelBlockTable table;
  final bool lighting;
}

class _Worker {
  _Worker(this.isolate, this.port);
  final Isolate isolate;
  final SendPort port;
  int pending = 0;

  // Main-isolate view of the column revisions cached on this physical worker.
  final LinkedHashMap<int, int> cachedRevisions = LinkedHashMap();
}

/// Worker isolate pool implementing [ChunkJobs] with:
/// - least-loaded scheduling for stateless [generate] jobs
/// - **strict spatial shard pinning** (`shardForChunk(cx, cz)`) for [mesh] jobs
/// - **per-worker LRU column revision caching**, eliding transfer of unchanged
///   32 KB neighbour column volumes across remeshes and adjacent chunks.
class ChunkWorkerPool implements RevisionAwareChunkJobs {
  ChunkWorkerPool(this.config, {int? workers}) : workers = workers ?? defaultWorkers {
    if (this.workers < 1) {
      throw ArgumentError.value(this.workers, 'workers', 'Expected at least 1 worker');
    }
  }

  static int get defaultWorkers => workersFor(Platform.numberOfProcessors);

  static int workersFor(int cores) => math.max(1, cores * 2 ~/ 3);

  /// Max cached `32 KB` columns held per worker isolate (`8 MB` per worker).
  static const int maxCachedColumnsPerWorker = 256;

  final ChunkWorkerConfig config;
  final int workers;

  final List<_Worker> _workers = [];
  final Map<int, _Worker> _byIndex = {};
  final ReceivePort _inbox = ReceivePort();
  final ReceivePort _exits = ReceivePort();
  final Map<int, Completer<Object?>> _waiting = {};
  final Map<int, _Worker> _owner = {};

  int _nextId = 1;
  bool _disposed = false;
  int _columnCacheHits = 0;
  int _columnCacheMisses = 0;

  int get columnCacheHits => _columnCacheHits;
  int get columnCacheMisses => _columnCacheMisses;

  /// Deterministic spatial shard index in `0 ..< workers` for chunk `(cx, cz)`.
  int shardForChunk(int cx, int cz) => (((cx * 73856093) ^ (cz * 83492791)) & 0x7fffffff) % _workers.length;

  Future<void> start() async {
    _inbox.listen(_onReply);
    _exits.listen(_onExit);
    for (var i = 0; i < workers; i++) {
      final ready = ReceivePort();
      final isolate = await Isolate.spawn(
        _workerMain,
        [ready.sendPort, _inbox.sendPort, config],
        paused: true,
        debugName: 'voxel-stream-worker-$i',
      );
      isolate.addErrorListener(ready.sendPort);
      isolate.addOnExitListener(ready.sendPort, response: 'exit');
      isolate.resume(isolate.pauseCapability!);
      final first = await ready.first;
      ready.close();
      if (first is! SendPort) {
        isolate.kill(priority: Isolate.immediate);
        if (first is List<Object?>) throw RemoteError(first[0] as String, first[1] as String);
        throw StateError('voxel-stream-worker-$i exited while starting');
      }
      final worker = _Worker(isolate, first);
      _byIndex[i] = worker;
      isolate.addOnExitListener(_exits.sendPort, response: i);
      _workers.add(worker);
    }
  }

  void _onReply(Object? message) {
    final list = message as List<Object?>;
    final id = list[0] as int;
    final c = _waiting.remove(id);
    _owner.remove(id)?.pending--;
    if (c == null) return;
    if (list.length == 4) {
      c.completeError(RemoteError(list[2] as String, list[3] as String));
    } else {
      c.complete(list[1]);
    }
  }

  void _onExit(Object? message) {
    final worker = _byIndex.remove(message as int);
    if (worker == null) return;
    _workers.remove(worker);
    for (final id in [
      for (final e in _owner.entries)
        if (e.value == worker) e.key,
    ]) {
      _owner.remove(id);
      _waiting.remove(id)?.completeError(StateError('voxel-stream-worker exited while running job $id'));
    }
  }

  _Worker _leastLoaded() {
    var best = _workers.first;
    for (var i = 1; i < _workers.length; i++) {
      if (_workers[i].pending < best.pending) best = _workers[i];
    }
    return best;
  }

  Future<Object?> _sendTo(_Worker w, List<Object?> payload) {
    if (_disposed) return Future.error(const ChunkJobCancelled('worker pool disposed'));
    if (_workers.isEmpty) return Future.error(StateError('no chunk worker alive'));
    final id = _nextId++;
    final c = Completer<Object?>();
    _waiting[id] = c;
    w.pending++;
    _owner[id] = w;
    w.port.send([id, ...payload]);
    return c.future;
  }

  @override
  Future<Uint8List> generate(int cx, int cz, [int dimension = 0]) async {
    if (_workers.isEmpty) throw StateError('no chunk worker alive');
    final bytes = await _sendTo(_leastLoaded(), ['gen', cx, cz, dimension]) as TransferableTypedData;
    return bytes.materialize().asUint8List();
  }

  @override
  Future<TerrainChunkMesh> mesh(int cx, int cz, List<Uint8List?> ring, {List<int>? ringRevisions}) =>
      meshWithRevisions(cx, cz, ring, ringRevisions ?? const []);

  @override
  Future<TerrainChunkMesh> meshWithRevisions(int cx, int cz, List<Uint8List?> ring, List<int> ringRevisions) async {
    if (_workers.isEmpty) throw StateError('no chunk worker alive');
    final w = _workers[shardForChunk(cx, cz)];
    final ringPayload = List<Object?>.filled(9, null);
    for (var i = 0; i < 9; i++) {
      final vol = ring[i];
      if (vol == null) continue;
      final ncx = cx + ChunkStreamer.ring[i].x;
      final ncz = cz + ChunkStreamer.ring[i].z;
      final key = ChunkStreamer.keyOf(ncx, ncz);
      final rev = ringRevisions.length == 9 ? ringRevisions[i] : 0;
      if (rev > 0 && w.cachedRevisions[key] == rev) {
        // Touch LRU entry cleanly and skip 32 KB byte transfer.
        w.cachedRevisions.remove(key);
        w.cachedRevisions[key] = rev;
        _columnCacheHits++;
        ringPayload[i] = [key, rev, null];
      } else {
        if (rev > 0) {
          w.cachedRevisions.remove(key);
          w.cachedRevisions[key] = rev;
          while (w.cachedRevisions.length > maxCachedColumnsPerWorker) {
            w.cachedRevisions.remove(w.cachedRevisions.keys.first);
          }
        }
        _columnCacheMisses++;
        ringPayload[i] = [
          key,
          rev,
          TransferableTypedData.fromList([vol]),
        ];
      }
    }

    final reply = (await _sendTo(w, ['mesh', cx, cz, ringPayload])) as List<Object?>;
    Uint32List quads(int i) {
      final td = reply[i] as TransferableTypedData;
      final bytes = td.materialize();
      return bytes.asUint32List();
    }

    Uint8List bytes(int i) => (reply[i] as TransferableTypedData).materialize().asUint8List();
    Uint16List u16(int i) => (reply[i] as TransferableTypedData).materialize().asUint16List();

    return TerrainChunkMesh(
      quads(0),
      quads(1),
      quads(2),
      quads(3),
      sky: bytes(4),
      block: bytes(5),
      sectionVisibility: u16(6),
      minY: reply[7] as double,
      maxY: reply[8] as double,
      aoVerts: reply[9] as int,
      ms: reply[10] as double,
    );
  }

  int get inflight => _waiting.length;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _exits.close();
    for (final w in _workers) {
      w.isolate.kill(priority: Isolate.immediate);
    }
    _workers.clear();
    _byIndex.clear();
    _inbox.close();
    for (final c in _waiting.values) {
      if (!c.isCompleted) c.completeError(const ChunkJobCancelled('worker pool disposed'));
    }
    _waiting.clear();
    _owner.clear();
  }
}

void _workerMain(List<Object?> args) {
  final ready = args[0] as SendPort;
  final out = args[1] as SendPort;
  final config = args[2] as ChunkWorkerConfig;
  final generator = config.generator();
  final mesher = config.table.mesher(lighting: config.lighting);
  final columnCache = <int, ({int rev, Uint8List bytes})>{};
  final port = ReceivePort();
  ready.send(port.sendPort);
  port.listen((message) {
    final list = message as List<Object?>;
    final id = list[0] as int;
    try {
      out.send([id, _run(generator, mesher, columnCache, list)]);
    } catch (e, st) {
      out.send([id, null, e.toString(), st.toString()]);
    }
  });
}

Object? _run(
  ChunkGenerator generator,
  ChunkMesher mesher,
  Map<int, ({int rev, Uint8List bytes})> columnCache,
  List<Object?> list,
) {
  final kind = list[1] as String;
  if (kind == 'gen') {
    final blocks = generator.generateIn(list[2] as int, list[3] as int, list[4] as int);
    return TransferableTypedData.fromList([blocks]);
  }
  if (kind != 'mesh') throw ArgumentError.value(kind, 'kind', 'unknown chunk job');

  final ringPayload = list[4] as List<Object?>;
  final ring = List<Uint8List?>.filled(9, null);
  for (var i = 0; i < 9; i++) {
    final entry = ringPayload[i] as List<Object?>?;
    if (entry == null) continue;
    final key = entry[0] as int;
    final rev = entry[1] as int;
    final td = entry[2] as TransferableTypedData?;
    if (td != null) {
      final vol = td.materialize().asUint8List();
      if (rev > 0) {
        columnCache.remove(key);
        columnCache[key] = (rev: rev, bytes: vol);
        while (columnCache.length > ChunkWorkerPool.maxCachedColumnsPerWorker) {
          columnCache.remove(columnCache.keys.first);
        }
      }
      ring[i] = vol;
    } else {
      final cached = columnCache.remove(key);
      if (cached == null || cached.rev != rev) {
        throw StateError('Worker column cache miss for key=$key rev=$rev');
      }
      columnCache[key] = cached;
      ring[i] = cached.bytes;
    }
  }

  final r = mesher.buildPacked(list[2] as int, list[3] as int, ring);
  return [
    TransferableTypedData.fromList([r.solidQuads]),
    TransferableTypedData.fromList([r.liquidQuads]),
    TransferableTypedData.fromList([r.cutoutQuads]),
    TransferableTypedData.fromList([r.glowQuads]),
    TransferableTypedData.fromList([r.sky]),
    TransferableTypedData.fromList([r.block]),
    TransferableTypedData.fromList([r.sectionVisibility]),
    r.minY,
    r.maxY,
    r.aoVerts,
    r.ms,
  ];
}
