import 'dart:typed_data';

import '../core/chunk_size.dart';
import 'terrain_visibility_builder.dart';

/// Zero-allocation Tommaso Checchi BFS cave & frustum visibility culler over
/// `16×16×16` terrain sections using their 15-bit [SectionVisibilityMask]s.
///
/// Reuses flat typed-data buffers across frames so steady-state per-frame
/// culling performs zero heap allocations.
final class TerrainVisibilityCuller {
  /// Creates a reusable terrain section visibility culler.
  TerrainVisibilityCuller();

  static const int _sectionsPerChunk = ChunkSize.sizeY ~/ 16; // 8
  static const int _startFace = 6;
  static const int _allEntriesVisited = 0x3F;

  int _minCx = 0;
  int _minCz = 0;
  int _spanX = 0;
  int _spanZ = 0;

  List<Uint16List?> _masks = const [];
  Uint8List _chunkVisible = Uint8List(0);
  Uint8List _visited = Uint8List(0);
  Int32List _queue = Int32List(0);

  /// Runs a monotonic 3D BFS from ([cameraX], [cameraY], [cameraZ]) over the
  /// chunk grid `[minCx..maxCx] × [minCz..maxCz]`, returning the number of
  /// chunks that have at least one visible `16³` section.
  ///
  /// Missing chunks (`sectionMasksAt(cx, cz) == null`) are treated as open
  /// ([SectionVisibilityMask.all]) so streaming holes never false-cull chunks
  /// behind them.
  ///
  /// When [intersectsFrustum] is provided, sections whose world AABB fails the
  /// test are rejected before traversal.
  int cull({
    required double cameraX,
    required double cameraY,
    required double cameraZ,
    required int minCx,
    required int maxCx,
    required int minCz,
    required int maxCz,
    required Uint16List? Function(int cx, int cz) sectionMasksAt,
    bool Function(double minX, double minY, double minZ, double maxX, double maxY, double maxZ)? intersectsFrustum,
  }) {
    if (minCx > maxCx || minCz > maxCz) {
      _spanX = 0;
      _spanZ = 0;
      return 0;
    }

    final spanX = maxCx - minCx + 1;
    final spanZ = maxCz - minCz + 1;
    final chunkCount = spanX * spanZ;
    final sectionCount = chunkCount * _sectionsPerChunk;

    _minCx = minCx;
    _minCz = minCz;
    _spanX = spanX;
    _spanZ = spanZ;

    if (_masks.length < chunkCount) {
      _masks = List<Uint16List?>.filled(chunkCount, null);
    }
    if (_chunkVisible.length < chunkCount) {
      _chunkVisible = Uint8List(chunkCount);
    } else {
      _chunkVisible.fillRange(0, chunkCount, 0);
    }
    if (_visited.length < sectionCount) {
      _visited = Uint8List(sectionCount);
    } else {
      _visited.fillRange(0, sectionCount, 0);
    }
    final maxQueue = sectionCount * 6;
    if (_queue.length < maxQueue) {
      _queue = Int32List(maxQueue);
    }

    for (var dx = 0; dx < spanX; dx++) {
      final cx = minCx + dx;
      final row = dx * spanZ;
      for (var dz = 0; dz < spanZ; dz++) {
        _masks[row + dz] = sectionMasksAt(cx, minCz + dz);
      }
    }

    final camCx = cameraX.floor() >> 4;
    final camCz = cameraZ.floor() >> 4;
    final camSy = cameraY.floor() >> 4;

    var head = 0;
    var tail = 0;
    var visibleChunks = 0;

    void seedSection(int dx, int sy, int dz, int dirMask, int entryFace) {
      final chunkIdx = dx * spanZ + dz;
      final secIdx = (chunkIdx << 3) | sy;
      if (_visited[secIdx] == _allEntriesVisited) return;
      if (intersectsFrustum != null && _visited[secIdx] == 0) {
        final wx = (minCx + dx) * 16.0;
        final wy = sy * 16.0;
        final wz = (minCz + dz) * 16.0;
        if (!intersectsFrustum(wx, wy, wz, wx + 16.0, wy + 16.0, wz + 16.0)) {
          _visited[secIdx] = _allEntriesVisited;
          return;
        }
      }
      if (_chunkVisible[chunkIdx] == 0 && _masks[chunkIdx] != null) {
        visibleChunks++;
      }
      _chunkVisible[chunkIdx] |= 1 << sy;
      final rawMask = _masks[chunkIdx]?[sy] ?? SectionVisibilityMask.all.raw;
      if (rawMask == 0) {
        _visited[secIdx] = _allEntriesVisited;
        return;
      }
      if (entryFace == _startFace || rawMask == SectionVisibilityMask.all.raw) {
        _visited[secIdx] = _allEntriesVisited;
      } else {
        final bit = 1 << entryFace;
        if ((_visited[secIdx] & bit) != 0) return;
        _visited[secIdx] |= bit;
      }
      _queue[tail++] = (secIdx << 9) | (dirMask << 3) | entryFace;
    }

    final insideX = camCx >= minCx && camCx <= maxCx;
    final insideZ = camCz >= minCz && camCz <= maxCz;
    final insideY = camSy >= 0 && camSy < _sectionsPerChunk;

    if (insideX && insideZ && insideY) {
      seedSection(camCx - minCx, camSy, camCz - minCz, 0, _startFace);
    } else if (camSy >= _sectionsPerChunk) {
      // Camera above the world: every chunk's top section is reachable from the sky.
      for (var dx = 0; dx < spanX; dx++) {
        for (var dz = 0; dz < spanZ; dz++) {
          seedSection(dx, _sectionsPerChunk - 1, dz, 1 << 0, 1);
        }
      }
    } else if (camSy < 0) {
      // Camera below bedrock: every chunk's bottom section is directly exposed.
      for (var dx = 0; dx < spanX; dx++) {
        for (var dz = 0; dz < spanZ; dz++) {
          seedSection(dx, 0, dz, 1 << 1, 0);
        }
      }
    } else {
      // Camera horizontally outside loaded bounds: seed all facing boundary sections.
      final seedSy = camSy.clamp(0, _sectionsPerChunk - 1);
      if (camCx < minCx) {
        for (var dz = 0; dz < spanZ; dz++) {
          seedSection(0, seedSy, dz, 1 << 3, _startFace);
        }
      } else if (camCx > maxCx) {
        for (var dz = 0; dz < spanZ; dz++) {
          seedSection(spanX - 1, seedSy, dz, 1 << 2, _startFace);
        }
      }
      if (camCz < minCz) {
        for (var dx = 0; dx < spanX; dx++) {
          seedSection(dx, seedSy, 0, 1 << 5, _startFace);
        }
      } else if (camCz > maxCz) {
        for (var dx = 0; dx < spanX; dx++) {
          seedSection(dx, seedSy, spanZ - 1, 1 << 4, _startFace);
        }
      }
    }

    final masks = _masks;
    final visited = _visited;
    final chunkVisible = _chunkVisible;
    final queue = _queue;
    const pairBit = TerrainVisibilityBuilder.pairBit;

    while (head < tail) {
      final entry = queue[head++];
      final entryFace = entry & 7;
      final dirMask = (entry >> 3) & 0x3F;
      final secIdx = entry >> 9;
      final chunkIdx = secIdx >> 3;
      final sy = secIdx & 7;
      final dx = chunkIdx ~/ spanZ;
      final dz = chunkIdx - dx * spanZ;

      final rawMask = masks[chunkIdx]?[sy] ?? SectionVisibilityMask.all.raw;
      final entryRow = entryFace * 6;

      for (var exitFace = 0; exitFace < 6; exitFace++) {
        // Monotonicity: never step opposite to a direction already taken from camera.
        if ((dirMask & (1 << (exitFace ^ 1))) != 0) continue;

        if (entryFace != _startFace && entryFace != exitFace) {
          final bit = pairBit[entryRow + exitFace];
          if (bit < 0 || (rawMask & (1 << bit)) == 0) continue;
        }

        var nx = dx;
        var nsy = sy;
        var nz = dz;
        switch (exitFace) {
          case 0:
            nsy = sy - 1;
            if (nsy < 0) continue;
          case 1:
            nsy = sy + 1;
            if (nsy >= _sectionsPerChunk) continue;
          case 2:
            nx = dx - 1;
            if (nx < 0) continue;
          case 3:
            nx = dx + 1;
            if (nx >= spanX) continue;
          case 4:
            nz = dz - 1;
            if (nz < 0) continue;
          default:
            nz = dz + 1;
            if (nz >= spanZ) continue;
        }

        final nChunkIdx = nx * spanZ + nz;
        final nSecIdx = (nChunkIdx << 3) | nsy;
        final nEntryFace = exitFace ^ 1;
        final nEntryBit = 1 << nEntryFace;
        final prevVisited = visited[nSecIdx];
        if ((prevVisited & nEntryBit) != 0) continue;

        if (intersectsFrustum != null && prevVisited == 0) {
          final wx = (minCx + nx) * 16.0;
          final wy = nsy * 16.0;
          final wz = (minCz + nz) * 16.0;
          if (!intersectsFrustum(wx, wy, wz, wx + 16.0, wy + 16.0, wz + 16.0)) {
            visited[nSecIdx] = _allEntriesVisited;
            continue;
          }
        }

        if (chunkVisible[nChunkIdx] == 0 && masks[nChunkIdx] != null) {
          visibleChunks++;
        }
        chunkVisible[nChunkIdx] |= 1 << nsy;

        final nRawMask = masks[nChunkIdx]?[nsy] ?? SectionVisibilityMask.all.raw;
        if (nRawMask == 0) {
          // Solid opaque section is visible itself (e.g. cave wall), but blocks traversal behind it.
          visited[nSecIdx] = _allEntriesVisited;
          continue;
        }

        if (nRawMask == SectionVisibilityMask.all.raw) {
          visited[nSecIdx] = _allEntriesVisited;
        } else {
          visited[nSecIdx] = prevVisited | nEntryBit;
        }
        queue[tail++] = (nSecIdx << 9) | ((dirMask | (1 << exitFace)) << 3) | nEntryFace;
      }
    }

    return visibleChunks;
  }

  /// Returns an 8-bit mask of which `16³` sections (`sy = 0..7`) of chunk
  /// ([cx], [cz]) were marked visible by the most recent [cull] call.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  int visibleSectionBits(int cx, int cz) {
    final dx = cx - _minCx;
    final dz = cz - _minCz;
    if (dx < 0 || dx >= _spanX || dz < 0 || dz >= _spanZ) return 0;
    return _chunkVisible[dx * _spanZ + dz];
  }

  /// Whether at least one `16³` section of chunk ([cx], [cz]) is visible.
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  @pragma('wasm:prefer-inline')
  bool isChunkVisible(int cx, int cz) => visibleSectionBits(cx, cz) != 0;
}
