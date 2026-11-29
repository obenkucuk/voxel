part of 'voxel_mesher.dart';

List<VoxelMeshPart> _meshBackingCaps(VoxelMeshJob job, _CompositeScratch scratch, {_RegionMeshCache? cache}) {
  final writer = _MeshWriter(const {}, kind: VoxelMeshKind.backingCaps);
  const capStrides = [1, _CompositeScratch.b * _CompositeScratch.b, _CompositeScratch.b];
  final ox = job.region.x * voxelRegionSize;
  final oy = job.region.y * voxelRegionSize;
  final oz = job.region.z * voxelRegionSize;
  final strips = scratch.beginBackingStrips();
  bool occupied(int x, int y, int z) =>
      scratch._blocks[x + 1 + (z + 1) * _CompositeScratch.b + (y + 1) * _CompositeScratch.b * _CompositeScratch.b] != 0;
  for (var y = 0; y < voxelRegionSize && oy + y < job.height; y++) {
    for (var z = 0; z < voxelRegionSize && oz + z < job.depth; z++) {
      final slot = y * voxelRegionSize + z;
      if (cache != null && cache.valid && cache.dirtyRows[slot] == 0) {
        _appendCapRow(cache.rows[slot], writer, scratch);
        continue;
      }
      final rowWriter = cache == null
          ? writer
          : _MeshWriter(const {}, kind: VoxelMeshKind.backingCaps, initialCapacity: 16);
      final rowStrips = cache == null ? null : <int>[];
      for (var x = 0; x < voxelRegionSize && ox + x < job.width; x++) {
        // All four joint spans share this 2³ source neighborhood. Read it once
        // in the template's X/Y/Z corner-bit order, then repeat the low side
        // along each non-joint axis. The loaded scratch includes the LOD halo.
        var neighborhood = 0;
        const stride = _CompositeScratch.b;
        final base = x + 1 + (z + 1) * stride + (y + 1) * stride * stride;
        for (var corner = 0; corner < 8; corner++) {
          final index = base + (corner & 1) + ((corner >> 1) & 1) * stride * stride + ((corner >> 2) & 1) * stride;
          if (scratch._blocks[index] != 0) neighborhood |= 1 << corner;
        }
        // Empty spans have no hull; full spans are already in the greedy skin.
        if (neighborhood == 0 || neighborhood == 255) continue;
        for (final gaps in const [3, 5, 6, 7]) {
          final qx = x * 2 + (gaps & 1);
          final qy = y * 2 + ((gaps >> 1) & 1);
          final qz = z * 2 + ((gaps >> 2) & 1);
          final mask = switch (gaps) {
            3 => (neighborhood & 15) | ((neighborhood & 15) << 4),
            5 => (neighborhood & 0x33) | ((neighborhood & 0x33) << 2),
            6 => (neighborhood & 0x55) | ((neighborhood & 0x55) << 1),
            _ => neighborhood,
          };
          final plan = _backingCapPlan(mask, gaps);
          if (plan.strips.isEmpty && plan.coarse.isEmpty) continue;
          final position = qx | (qy << 7) | (qz << 14);
          for (final entry in plan.strips) {
            final strip = entry.strip;
            int q(int axis) => axis == 0
                ? qx
                : axis == 1
                ? qy
                : qz;
            final u = (strip.axis + 1) % 3, v = (strip.axis + 2) % 3;
            if (rowStrips == null) {
              scratch.addBackingStrip(entry.kind, strip, q(u), q(v), q(strip.axis));
            } else {
              rowStrips.add(entry.kind);
              rowStrips.add(_PackedCapCoord.pack(q(u), q(v), q(strip.axis)).raw);
            }
          }
          if (job.step > 1) {
            for (final entry in plan.coarse) {
              if (!backingTriangleCovered(entry.triangle, qx, qy, qz, occupied)) {
                rowWriter.record(position, entry.code, voxelFillerColor & 0xFFFFFF);
              }
            }
            continue;
          }
          var lowCovered = -1, highCovered = -1;
          for (final entry in plan.fine) {
            if (entry.side != 0) {
              final low = entry.side == 1;
              var covered = low ? lowCovered : highCovered;
              if (covered < 0) {
                final axis = plan.faceAxis;
                final faceBase = base + (low ? -capStrides[axis] : capStrides[axis]);
                final du = capStrides[(axis + 1) % 3], dv = capStrides[(axis + 2) % 3];
                covered =
                    scratch._blocks[faceBase] != 0 ||
                        scratch._blocks[faceBase + du] != 0 ||
                        scratch._blocks[faceBase + dv] != 0 ||
                        scratch._blocks[faceBase + du + dv] != 0
                    ? 1
                    : 0;
                if (low) {
                  lowCovered = covered;
                } else {
                  highCovered = covered;
                }
              }
              if (covered == 1) continue;
            }
            rowWriter.record(position, entry.code, voxelFillerColor & 0xFFFFFF);
          }
        }
      }
      if (cache != null) {
        final parts = rowWriter.finish();
        final row = parts.isEmpty && rowStrips!.isEmpty ? null : _CapRow(parts, Uint32List.fromList(rowStrips!));
        cache.rows[slot] = row;
        cache.rebuiltRows++;
        _appendCapRow(row, writer, scratch);
      }
    }
  }
  for (final entry in strips) {
    final strip = entry.strip;
    final axis = strip.axis;
    var low = entry.low, high = entry.high;
    while (low != 0 || high != 0) {
      final start = low != 0 ? _ctz32(low) : 32 + _ctz32(high);
      final shifted = start < 32 ? low >>> start : high >>> (start - 32);
      final inverse = (~shifted).toUnsigned(32);
      var length = inverse == 0 ? 32 : _ctz32(inverse);
      if (start < 32 && start + length == 32 && high & 1 != 0) {
        final inverseHigh = (~high).toUnsigned(32);
        length += inverseHigh == 0 ? 32 : _ctz32(inverseHigh);
      }
      final end = start + length;
      if (start < 32) {
        final count = end < 32 ? length : 32 - start;
        low &= ~(count == 32 ? 0xffffffff : ((1 << count) - 1) << start);
      }
      if (end > 32) {
        final first = start < 32 ? 0 : start - 32;
        final count = end - 32 - first;
        high &= ~(count == 32 ? 0xffffffff : ((1 << count) - 1) << first);
      }
      final position = switch (axis) {
        0 => start | (entry.u << 7) | (entry.v << 14),
        1 => entry.v | (start << 7) | (entry.u << 14),
        _ => entry.u | (entry.v << 7) | (start << 14),
      };
      // Nine corner-ID bits, two extrusion-axis bits, six extra-span bits.
      // A region contains at most 64 spans; this remains exact in float32.
      // Decode the final alternating boundary, not a linear cube-width scale.
      final extension = (axis << 9) | ((end - start - 1) << 11);
      final first = strip.first;
      writer.record(position, first.a | (first.b << 3) | (first.c << 6) | extension, voxelFillerColor & 0xFFFFFF);
      final second = strip.second;
      writer.record(position, second.a | (second.b << 3) | (second.c << 6) | extension, voxelFillerColor & 0xFFFFFF);
    }
  }
  return writer.finish();
}

void _appendCapRow(_CapRow? row, _MeshWriter writer, _CompositeScratch scratch) {
  if (row == null) return;
  writer.append(row.parts);
  for (var i = 0; i < row.strips.length; i += 2) {
    final kind = row.strips[i];
    final coord = _PackedCapCoord(row.strips[i + 1]);
    scratch.addBackingStrip(kind, _backingStripTypes[kind], coord.u, coord.v, coord.span);
  }
}

// Finite, immutable plans derived from the shared hull templates. Geometry and
// source triangle order are unchanged; only mask-dependent decisions are cached.
class _BackingCapPlan {
  const _BackingCapPlan(this.strips, this.coarse, this.fine, this.faceAxis);
  final List<({BackingStrip strip, int kind})> strips;
  final List<({BackingJunctionTriangle triangle, int code})> coarse;
  // side: 0 = diagonal, 1 = low adjacent core, 2 = high adjacent core.
  final List<({int code, int side})> fine;
  final int faceAxis;
}

final _backingCapPlans = List<_BackingCapPlan?>.filled(256 * 4, null);
final _backingStripKinds = <(int, int), int>{};
final _backingStripTypes = <BackingStrip>[];

class _BackingStripGroup {
  _BackingStripGroup(this.strip, this.u, this.v);
  final BackingStrip strip;
  final int u, v;
  int low = 0, high = 0;
}

_BackingCapPlan _backingCapPlan(int mask, int gaps) {
  final slot =
      (mask << 2) |
      (gaps == 3
          ? 0
          : gaps == 5
          ? 1
          : gaps == 6
          ? 2
          : 3);
  final cached = _backingCapPlans[slot];
  if (cached != null) return cached;
  final strips = <({BackingStrip strip, int kind})>[];
  var paired = 0;
  for (final strip in backingStrips(mask)) {
    final transverse = 7 & ~(1 << strip.axis);
    if (gaps & transverse != transverse) continue;
    final kind = _backingStripKinds.putIfAbsent((strip.axis, strip.code), () {
      _backingStripTypes.add(strip);
      return _backingStripKinds.length;
    });
    strips.add((strip: strip, kind: kind));
    paired |= strip.sourceMask;
  }
  final coarse = <({BackingJunctionTriangle triangle, int code})>[];
  final fine = <({int code, int side})>[];
  final triangles = backingJunctionTemplate(mask)?.triangles ?? const [];
  var faceAxis = 0;
  for (var index = 0; index < triangles.length; index++) {
    if (paired & (1 << index) != 0) continue;
    final t = triangles[index];
    final code = t.a | (t.b << 3) | (t.c << 6);
    coarse.add((triangle: t, code: code));
    final flat = 7 & ~((t.a ^ t.b) | (t.a ^ t.c));
    if (flat & gaps != 0) continue;
    var side = 0;
    if (flat != 0) {
      faceAxis = flat == 1
          ? 0
          : flat == 2
          ? 1
          : 2;
      side = t.a & flat == 0 ? 1 : 2;
    }
    fine.add((code: code, side: side));
  }
  return _backingCapPlans[slot] = _BackingCapPlan(
    List.unmodifiable(strips),
    List.unmodifiable(coarse),
    List.unmodifiable(fine),
    faceAxis,
  );
}
