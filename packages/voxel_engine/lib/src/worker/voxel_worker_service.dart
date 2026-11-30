import 'dart:collection';
import 'dart:typed_data';

import 'package:squadron/squadron.dart';

import '../core/bounded_chunk_table.dart';
import '../core/voxel_chunk.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_preparation_profile.dart';
import '../codec/vox_reader.dart';
import '../core/voxel_chunk_snapshot.dart';
import '../codec/voxel_compiled_codec.dart';
import '../meshing/voxel_mesh_types.dart';
import '../meshing/voxel_mesher.dart';
import '../core/voxel_model.dart';
import '../spatial/parallel_ordered_raycaster.dart';
import 'voxel_worker_buffers.dart';
import 'voxel_worker_protocol.dart';

/// Each physical worker holds independent state per scene. The methods are
/// synchronous: a mesh and its chunk updates are one atomic service operation.
class VoxelWorkerService implements WorkerService {
  final _sessions = <int, _MeshSession>{};
  final _integer = Squadron.converter.value<int>();
  _ScanModelState? _scanModel;
  _ScanModelState? _scanOverlay;
  Uint32List? _scanRayHits;
  Uint32List? _scanSeen;

  @override
  late final operations = OperationsMap({
    VoxelWorkerCommand.mesh: (request) => _mesh(request.args),
    VoxelWorkerCommand.clear: (request) {
      _sessions.remove(_integer(request.args[0]));
      return null;
    },
    VoxelWorkerCommand.decode: (request) {
      final bytes = unpackBytes(request.args[0] as Object);
      final hash = request.args[1] as String?;
      return packModel(
        hash == null ? readVox(bytes) : VoxelCompiledCodec.decodeGzip(bytes, expectedSourceSha256: hash),
      );
    },
    VoxelWorkerCommand.decodeCompiled: (request) {
      final bytes = unpackBytes(request.args[0] as Object);
      final hash = request.args[1] as String?;
      final decoded = VoxelCompiledCodec.decodeGzipWithMetadata(bytes, expectedSourceSha256: hash);
      return [
        packModel(decoded.model),
        decoded.sourceSha256,
        if (decoded.metadata != null) packBytes(decoded.metadata!) else null,
      ];
    },
    VoxelWorkerCommand.status: (_) => {
      'sessions': _sessions.length,
      'cachedChunks': _sessions.values.fold<int>(0, (n, s) => n + s.cache.length),
    },
    VoxelWorkerCommand.visibilityScan: (request) => _visibilityScan(request.args),
  });

  _ScanModelState? _applyScanGrid(List<Object?>? payload, _ScanModelState? current) {
    if (payload == null) return null;
    final tag = payload[0];
    if (tag is bool) {
      return _applyLegacySnapshotDelta(payload, current);
    }
    final mode = _integer(tag);
    if (mode == 0) return current;
    if (mode == 1) {
      final width = _integer(payload[1]);
      final height = _integer(payload[2]);
      final depth = _integer(payload[3]);
      final chunks = payload[4] as List<Object?>;
      final state = _ScanModelState(width: width, height: height, depth: depth);
      for (final rawRow in chunks) {
        final row = rawRow as List<Object?>;
        state.setChunk(_integer(row[0]), _integer(row[1]), _integer(row[2]), _decodeOccupancyChunk(row));
      }
      return state;
    }
    if (mode == 2) {
      final fullReset = payload[1] as bool;
      final width = _integer(payload[2]);
      final height = _integer(payload[3]);
      final depth = _integer(payload[4]);
      final removed = payload[5] as List;
      final updates = payload[6] as List;
      final state =
          (!fullReset &&
              current != null &&
              current.width == width &&
              current.height == height &&
              current.depth == depth)
          ? current
          : _ScanModelState(width: width, height: height, depth: depth);
      for (final rawKey in removed) {
        final key = decodeChunkKey(rawKey);
        state.removeChunk(key.x, key.y, key.z);
      }
      for (final rawRow in updates) {
        final row = rawRow as List<Object?>;
        final cx = _integer(row[0]);
        final cy = _integer(row[1]);
        final cz = _integer(row[2]);
        if (row[3] == null) {
          state.setChunk(cx, cy, cz, _ScanSolidChunk.instance);
        } else {
          state.setChunk(cx, cy, cz, _decodeOccupancyChunk(row, fullySolid: false));
        }
      }
      return state;
    }
    throw StateError('Unknown scan grid mode: $mode');
  }

  VoxelChunkReader _decodeOccupancyChunk(List<Object?> row, {bool? fullySolid}) {
    final bytes = unpackBytes(row[3] as Object);
    final aligned = (bytes.offsetInBytes & 3) == 0 ? bytes : Uint8List.fromList(bytes);
    final bits = aligned.buffer.asUint32List(aligned.offsetInBytes, aligned.lengthInBytes >> 2);
    final subMask = Uint32List(2)
      ..[0] = _integer(row[4])
      ..[1] = _integer(row[5]);
    return _ScanMaskChunk(bits, subMask, fullySolid: fullySolid);
  }

  _ScanModelState _applyLegacySnapshotDelta(List<Object?> payload, _ScanModelState? current) {
    final fullReset = payload[0] as bool;
    final width = _integer(payload[1]);
    final height = _integer(payload[2]);
    final depth = _integer(payload[3]);
    final removed = payload[4] as List;
    final updates = payload[5] as List;

    final state =
        (!fullReset && current != null && current.width == width && current.height == height && current.depth == depth)
        ? current
        : _ScanModelState(width: width, height: height, depth: depth);

    for (final rawKey in removed) {
      final key = decodeChunkKey(rawKey);
      state.removeChunk(key.x, key.y, key.z);
    }
    for (final rawRow in updates) {
      final row = rawRow as List;
      state.setChunk(
        _integer(row[0]),
        _integer(row[1]),
        _integer(row[2]),
        VoxelChunkSnapshot.decode(unpackBytes(row[3] as Object)),
      );
    }
    return state;
  }

  List<Object> _visibilityScan(List<Object?> args) {
    final model = _scanModel = _applyScanGrid(args[0] as List<Object?>, _scanModel)!;
    final overlay = _scanOverlay = _applyScanGrid(args[1] as List<Object?>?, _scanOverlay);
    final resolution = _integer(args[2]);
    final ox = (args[3] as num).toDouble();
    final oy = (args[4] as num).toDouble();
    final oz = (args[5] as num).toDouble();
    final dx = (args[6] as num).toDouble();
    final dy = (args[7] as num).toDouble();
    final dz = (args[8] as num).toDouble();
    final sx = (args[9] as num).toDouble();
    final sy = (args[10] as num).toDouble();
    final sz = (args[11] as num).toDouble();
    final ux = (args[12] as num).toDouble();
    final uy = (args[13] as num).toDouble();
    final uz = (args[14] as num).toDouble();

    final width = model.width, height = model.height, depth = model.depth;
    final cellCount = width * height * depth;
    final totalRays = resolution * resolution;
    var rayHits = _scanRayHits;
    if (rayHits == null || rayHits.length != totalRays) {
      rayHits = _scanRayHits = Uint32List(totalRays);
    }
    final unique = <int>[];
    Uint32List? seen;
    if (cellCount > 0 && cellCount <= (1 << 18)) {
      final words = (cellCount + 31) >> 5;
      seen = _scanSeen;
      if (seen == null || seen.length < words) {
        seen = _scanSeen = Uint32List(words);
      } else {
        seen.fillRange(0, words, 0);
      }
    }
    final seenSet = seen == null ? <int>{} : null;
    final modelBounds = model.occupiedBounds();
    final overlayBounds = overlay?.occupiedBounds();
    var occMinX = width, occMinY = height, occMinZ = depth;
    var occMaxX = 0, occMaxY = 0, occMaxZ = 0;
    if (modelBounds != null) {
      occMinX = modelBounds.minX;
      occMinY = modelBounds.minY;
      occMinZ = modelBounds.minZ;
      occMaxX = modelBounds.maxX;
      occMaxY = modelBounds.maxY;
      occMaxZ = modelBounds.maxZ;
    }
    if (overlayBounds != null) {
      if (overlayBounds.minX < occMinX) occMinX = overlayBounds.minX;
      if (overlayBounds.minY < occMinY) occMinY = overlayBounds.minY;
      if (overlayBounds.minZ < occMinZ) occMinZ = overlayBounds.minZ;
      if (overlayBounds.maxX > occMaxX) occMaxX = overlayBounds.maxX;
      if (overlayBounds.maxY > occMaxY) occMaxY = overlayBounds.maxY;
      if (overlayBounds.maxZ > occMaxZ) occMaxZ = overlayBounds.maxZ;
    }
    if (occMinX >= occMaxX || occMinY >= occMaxY || occMinZ >= occMaxZ) {
      rayHits.fillRange(0, totalRays, 0);
      final emptyUnique = Uint32List(0);
      return [
        packBytes(Uint8List.view(rayHits.buffer, rayHits.offsetInBytes, rayHits.lengthInBytes)),
        packBytes(Uint8List.view(emptyUnique.buffer, emptyUnique.offsetInBytes, 0)),
      ];
    }

    final raycaster = ParallelOrderedRaycaster(
      model: model,
      overlay: overlay,
      dx: dx,
      dy: dy,
      dz: dz,
      minX: occMinX,
      minY: occMinY,
      minZ: occMinZ,
      maxX: occMaxX,
      maxY: occMaxY,
      maxZ: occMaxZ,
    );

    var ray = 0;
    for (var row = 0; row < resolution; row++) {
      final rowOx = ox + ux * row;
      final rowOy = oy + uy * row;
      final rowOz = oz + uz * row;
      for (var column = 0; column < resolution; column++, ray++) {
        final index = raycaster.traceIndex(rowOx + sx * column, rowOy + sy * column, rowOz + sz * column);
        if (index >= 0) {
          rayHits[ray] = index + 1;
          if (seen != null) {
            final word = index >> 5;
            final mask = 1 << (index & 31);
            if ((seen[word] & mask) == 0) {
              seen[word] |= mask;
              unique.add(index);
            }
          } else if (seenSet!.add(index)) {
            unique.add(index);
          }
        } else {
          rayHits[ray] = 0;
        }
      }
    }
    final uniqueHits = Uint32List.fromList(unique);
    return [
      packBytes(Uint8List.view(rayHits.buffer, rayHits.offsetInBytes, rayHits.lengthInBytes)),
      packBytes(Uint8List.view(uniqueHits.buffer, uniqueHits.offsetInBytes, uniqueHits.lengthInBytes)),
    ];
  }

  List<Object> _mesh(List<Object?> args) {
    final session = _sessions.putIfAbsent(_integer(args[0]), _MeshSession.new);
    final watch = Stopwatch()..start();
    for (final key in args[10] as List) {
      session.cache.remove(PackedChunkKey.fromKey(decodeChunkKey(key)).raw);
    }
    for (final value in args[9] as List) {
      final update = value as List;
      session.cache[PackedChunkKey.fromKey(decodeChunkKey(update[0])).raw] = VoxelChunkSnapshot.decode(
        unpackBytes(update[1] as Object),
      );
    }
    final keys = (args[8] as List).map(decodeChunkKey);
    final chunks = {for (final key in keys) key: session.cache[PackedChunkKey.fromKey(key).raw]!};
    if (session.cache.length > VoxelWorkerCommand.maxCachedChunks) {
      throw StateError('Worker snapshot cache exceeded its bound.');
    }
    final decodeMicros = watch.elapsedMicroseconds;
    watch.reset();
    final parts = session.mesher.mesh(
      VoxelMeshJob(
        region: decodeChunkKey(args[1]),
        width: _integer(args[2]),
        height: _integer(args[3]),
        depth: _integer(args[4]),
        step: _integer(args[5]),
        renderColors: Squadron.converter.map<int, int>()(args[6]),
        rounded: args[7] as bool,
        chunks: chunks,
      ),
    );
    final meshMicros = watch.elapsedMicroseconds;
    final packStart = preparationNowMicros();
    final records = [
      for (final part in parts)
        packBytes(Uint8List.view(part.records.buffer, part.records.offsetInBytes, part.records.lengthInBytes)),
    ];
    session.jobs++;
    session.decodeMicros += decodeMicros;
    session.meshMicros += meshMicros;
    session.packMicros += preparationNowMicros() - packStart;
    return [
      records,
      [for (final part in parts) part.kind.index],
      {
        'workerJobsCompleted': session.jobs,
        'workerPreparationProfiling': voxelPreparationProfiling,
        'workerLastDecodeMs': decodeMicros / 1000,
        'workerLastMeshMs': meshMicros / 1000,
        'workerTotalDecodeMs': session.decodeMicros / 1000,
        'workerTotalMeshMs': session.meshMicros / 1000,
        'workerTotalResultPackMs': session.packMicros / 1000,
        'workerCachedChunks': session.cache.length,
        'workerCachePayloadBytes': session.cache.values.fold<int>(0, (n, c) => n + c.byteLength),
        ...session.mesher.measurementStats,
      },
    ];
  }
}

final class _MeshSession {
  final cache = HashMap<int, VoxelChunkSnapshot>();
  final mesher = VoxelMesher();
  int jobs = 0, decodeMicros = 0, meshMicros = 0, packMicros = 0;
}

final class _ScanSolidChunk implements VoxelChunkReader {
  const _ScanSolidChunk._();

  static const instance = _ScanSolidChunk._();

  @override
  bool get isFullySolid => true;

  @override
  VoxelChunkOccupancy? get occupancy => null;

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get(int index) => 1;

  @override
  void forEachOccupied(void Function(int index, int color) visit) {
    for (var i = 0; i < voxelChunkVolume; i++) {
      visit(i, 1);
    }
  }
}

final class _ScanMaskChunk implements VoxelChunkReader {
  _ScanMaskChunk(this.bits, this.subMask, {bool? fullySolid})
    : _occupancy = VoxelChunkOccupancy(bits, subMask),
      _fullySolid = fullySolid ?? _isAllOnes(bits);

  static bool _isAllOnes(Uint32List bits) {
    for (var i = 0; i < 128; i++) {
      if (bits[i] != 0xFFFFFFFF) return false;
    }
    return true;
  }

  final Uint32List bits;
  final Uint32List subMask;
  final VoxelChunkOccupancy _occupancy;
  final bool _fullySolid;

  @override
  bool get isFullySolid => _fullySolid;

  @override
  VoxelChunkOccupancy? get occupancy => _fullySolid ? null : _occupancy;

  @override
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int get(int index) => (bits[index >> 5] & (1 << (index & 31))) != 0 ? 1 : 0;

  @override
  void forEachOccupied(void Function(int index, int color) visit) {
    for (var w = 0; w < 128; w++) {
      var word = bits[w];
      if (word == 0) continue;
      final base = w << 5;
      while (word != 0) {
        final lsb = word & -word;
        visit(base + (lsb.bitLength - 1), 1);
        word ^= lsb;
      }
    }
  }
}

final class _ScanModelState implements VoxelGridReader {
  _ScanModelState({required this.width, required this.height, required this.depth})
    : _chunks = BoundedChunkTable<VoxelChunkReader>(width: width, height: height, depth: depth, maxFlatChunks: 65536);

  @override
  int get minX => 0;

  @override
  int get minY => 0;

  @override
  int get minZ => 0;

  @override
  int get maxX => width;

  @override
  int get maxY => height;

  @override
  int get maxZ => depth;

  @override
  final int width;
  @override
  final int height;
  @override
  final int depth;

  final BoundedChunkTable<VoxelChunkReader> _chunks;
  bool _boundsDirty = true;
  ({int minX, int minY, int minZ, int maxX, int maxY, int maxZ})? _cachedBounds;

  void setChunk(int cx, int cy, int cz, VoxelChunkReader chunk) {
    _boundsDirty = true;
    _chunks.setAt(cx, cy, cz, chunk);
  }

  void removeChunk(int cx, int cy, int cz) {
    _boundsDirty = true;
    _chunks.removeAt(cx, cy, cz);
  }

  ({int minX, int minY, int minZ, int maxX, int maxY, int maxZ})? occupiedBounds() {
    if (!_boundsDirty) return _cachedBounds;
    _boundsDirty = false;
    if (_chunks.isEmpty) return _cachedBounds = null;
    var minCx = _chunks.chunksX, minCy = _chunks.chunksY, minCz = _chunks.chunksZ;
    var maxCx = -1, maxCy = -1, maxCz = -1;
    for (final packed in _chunks.packedKeys) {
      final k = PackedChunkKey(packed);
      final cx = k.x, cy = k.y, cz = k.z;
      if (cx < minCx) minCx = cx;
      if (cy < minCy) minCy = cy;
      if (cz < minCz) minCz = cz;
      if (cx > maxCx) maxCx = cx;
      if (cy > maxCy) maxCy = cy;
      if (cz > maxCz) maxCz = cz;
    }
    if (maxCx < 0) return _cachedBounds = null;
    final maxX = (maxCx + 1) * 16;
    final maxY = (maxCy + 1) * 16;
    final maxZ = (maxCz + 1) * 16;
    return _cachedBounds = (
      minX: minCx * 16,
      minY: minCy * 16,
      minZ: minCz * 16,
      maxX: maxX < width ? maxX : width,
      maxY: maxY < height ? maxY : height,
      maxZ: maxZ < depth ? maxZ : depth,
    );
  }

  @override
  VoxelChunkReader? chunkAt(int cx, int cy, int cz) => _chunks.at(cx, cy, cz);

  @override
  VoxelChunkReader? chunkReader(ChunkKey key) => _chunks.at(key.x, key.y, key.z);
}
