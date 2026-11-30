import 'dart:typed_data';

import '../core/voxel_bit_ops.dart';
import '../core/voxel_coords.dart';
import '../core/voxel_mask_grid.dart';
import 'voxel_mesh_types.dart';

final class _MaskScratch {
  // Padded 34x34x34 bit-rows along X, Y, Z.
  // For axis:
  //   axis 0 (+X/-X): u = Y (0..31 bits in row), plane = X (-1..32), v = Z (-1..32)
  //   axis 1 (+Y/-Y): u = Z (0..31 bits in row), plane = Y (-1..32), v = X (-1..32)
  //   axis 2 (+Z/-Z): u = X (0..31 bits in row), plane = Z (-1..32), v = Y (-1..32)
  static const int stride = 34;
  final Uint32List occX = Uint32List(stride * stride);
  final Uint32List occY = Uint32List(stride * stride);
  final Uint32List occZ = Uint32List(stride * stride);
  final Uint32List rows = Uint32List(voxelRegionSize);

  void clear() {
    occX.fillRange(0, occX.length, 0);
    occY.fillRange(0, occY.length, 0);
    occZ.fillRange(0, occZ.length, 0);
  }
}

final _maskScratch = _MaskScratch();

/// Builds `8-byte` greedy face [VoxelMeshPart] batches per occupied `32³` region
/// directly from [grid] using 32-bit binary column culling and CTZ greedy merging.
List<({ChunkKey region, List<VoxelMeshPart> parts})> meshMaskRegions(VoxelMaskGrid grid, {int rgb = 0xFFFFFF}) {
  if (grid.isEmpty) return const [];
  final regions = <int, ChunkKey>{};
  for (final chunk in grid.chunks) {
    final rx = chunk.cx >> 1, ry = chunk.cy >> 1, rz = chunk.cz >> 1;
    regions.putIfAbsent(VoxelMaskGrid.packChunkKey(rx, ry, rz), () => (x: rx, y: ry, z: rz));
  }

  final scratch = _maskScratch;
  final out = <({ChunkKey region, List<VoxelMeshPart> parts})>[];
  final encodedRgb = rgb & 0xFFFFFF;

  for (final region in regions.values) {
    scratch.clear();
    final rx = region.x, ry = region.y, rz = region.z;
    final baseX = rx * voxelRegionSize;
    final baseY = ry * voxelRegionSize;
    final baseZ = rz * voxelRegionSize;

    // Load interior 32^3 bits plus 1-cell halo from adjacent chunks if present.
    for (var dy = -1; dy <= 2; dy++) {
      final cy = ry * 2 + dy;
      if (cy < 0) continue;
      for (var dz = -1; dz <= 2; dz++) {
        final cz = rz * 2 + dz;
        if (cz < 0) continue;
        for (var dx = -1; dx <= 2; dx++) {
          final cx = rx * 2 + dx;
          if (cx < 0) continue;
          final chunk = grid.chunkAt(cx, cy, cz);
          if (chunk == null) continue;
          final lxMin = dx == -1 ? 15 : 0;
          final lxMax = dx == 2 ? 0 : 15;
          final lyMin = dy == -1 ? 15 : 0;
          final lyMax = dy == 2 ? 0 : 15;
          final lzMin = dz == -1 ? 15 : 0;
          final lzMax = dz == 2 ? 0 : 15;
          final offX = dx * 16;
          final offY = dy * 16;
          final offZ = dz * 16;
          final occX = scratch.occX, occY = scratch.occY, occZ = scratch.occZ;
          final bits = chunk.bits;
          for (var ly = lyMin; ly <= lyMax; ly++) {
            final py = offY + ly; // -1..32
            for (var lz = lzMin; lz <= lzMax; lz++) {
              final pz = offZ + lz; // -1..32
              final halfWord = (ly << 3) | (lz >> 1);
              final row16 = (lz.isEven ? bits[halfWord] : (bits[halfWord] >>> 16)) & 0xFFFF;
              if (row16 == 0) continue;
              var m = row16 & (bitRange32(lxMin, lxMax - lxMin + 1));
              while (m != 0) {
                final lx = ctz32(m);
                m &= m - 1;
                final px = offX + lx; // -1..32
                // Axis 0 (normal=X, u=Y, v=Z): valid when py in 0..31 && pz in 0..31.
                if (py >= 0 && py < 32 && pz >= 0 && pz < 32) {
                  occX[(pz + 1) * _MaskScratch.stride + (px + 1)] |= 1 << py;
                }
                // Axis 1 (normal=Y, u=Z, v=X): valid when pz in 0..31 && px in 0..31.
                if (pz >= 0 && pz < 32 && px >= 0 && px < 32) {
                  occY[(px + 1) * _MaskScratch.stride + (py + 1)] |= 1 << pz;
                }
                // Axis 2 (normal=Z, u=X, v=Y): valid when px in 0..31 && py in 0..31.
                if (px >= 0 && px < 32 && py >= 0 && py < 32) {
                  occZ[(py + 1) * _MaskScratch.stride + (pz + 1)] |= 1 << px;
                }
              }
            }
          }
        }
      }
    }

    final parts = <VoxelMeshPart>[];
    final maxP = [
      (grid.width - baseX).clamp(0, voxelRegionSize),
      (grid.height - baseY).clamp(0, voxelRegionSize),
      (grid.depth - baseZ).clamp(0, voxelRegionSize),
    ];
    final occAxes = [scratch.occX, scratch.occY, scratch.occZ];
    final rows = scratch.rows;

    var count = 0;
    var buf = Uint32List(192 * VoxelMeshRecord.wordsPerRecord);

    void emitQuad(int axis, int sign, int plane, int u, int v, int du, int dv) {
      if (count * VoxelMeshRecord.wordsPerRecord == buf.length) {
        if (count == maxQuadsPerPart) {
          parts.add(VoxelMeshPart(buf, kind: VoxelMeshKind.faces));
          buf = Uint32List(192 * VoxelMeshRecord.wordsPerRecord);
          count = 0;
        } else {
          final nextCap = (count * 2).clamp(1, maxQuadsPerPart);
          buf = Uint32List(nextCap * VoxelMeshRecord.wordsPerRecord)..setAll(0, buf);
        }
      }
      final subPlane = (plane + (sign > 0 ? 1 : 0)) << 1;
      final subU = u << 1, subV = v << 1, subDu = du << 1, subDv = dv << 1;
      final face = axis * 2 + (sign > 0 ? 0 : 1);
      final pos = switch (axis) {
        0 => subPlane | (subU << 7) | (subV << 14),
        1 => subV | (subPlane << 7) | (subU << 14),
        _ => subU | (subV << 7) | (subPlane << 14),
      };
      final base = count * VoxelMeshRecord.wordsPerRecord;
      buf[base] = VoxelMeshRecord.packFaceWord0(pos, face, subDu);
      buf[base + 1] = VoxelMeshRecord.packFaceWord1(encodedRgb, subDv);
      count++;
    }

    for (var axis = 0; axis < 3; axis++) {
      final np = maxP[axis];
      final nv = maxP[(axis + 2) % 3];
      final occ = occAxes[axis];
      for (final sign in const [-1, 1]) {
        for (var plane = 0; plane < np; plane++) {
          var filled = 0;
          for (var j = 0; j < nv; j++) {
            final idx = (j + 1) * _MaskScratch.stride + plane + 1;
            final exposed = (occ[idx] & ~occ[idx + sign]).toUnsigned(32);
            rows[j] = exposed;
            filled |= exposed;
          }
          if (filled == 0) continue;
          for (var j = 0; j < nv; j++) {
            while (rows[j] != 0) {
              final rowBits = rows[j];
              final i = ctz32(rowBits);
              final shifted = rowBits >>> i;
              final inv = (~shifted).toUnsigned(32);
              final w = inv == 0 ? 32 - i : ctz32(inv);
              final bitMask = bitRange32(i, w);
              var h = 1;
              while (j + h < nv && (rows[j + h] & bitMask) == bitMask) {
                h++;
              }
              emitQuad(axis, sign, plane, i, j, w, h);
              final clear = ~bitMask;
              for (var y = 0; y < h; y++) {
                rows[j + y] &= clear;
              }
            }
          }
        }
      }
    }
    if (count > 0) {
      final wordCount = count * VoxelMeshRecord.wordsPerRecord;
      final trimmed = wordCount == buf.length ? buf : (Uint32List(wordCount)..setRange(0, wordCount, buf));
      parts.add(VoxelMeshPart(trimmed, kind: VoxelMeshKind.faces));
    }
    if (parts.isNotEmpty) {
      out.add((region: region, parts: List.unmodifiable(parts)));
    }
  }
  return out;
}

/// Sparse 32-bit binary greedy exterior face builder across arbitrarily large
/// [VoxelMaskGrid] worlds. Stitches chunk-aligned runs across `16³` boundaries
/// without allocating voxel-volume arrays or boxed tuple sets.
List<VoxelMaskFace> greedyMaskFaces(VoxelMaskGrid grid) {
  if (grid.isEmpty) return const [];
  final slices = <(int, int, int), List<({int u, int v, int w, int h})>>{};
  final rowMasks = Uint32List(16);

  for (final chunk in grid.chunks) {
    final cx = chunk.cx, cy = chunk.cy, cz = chunk.cz;
    final bits = chunk.bits;

    // Neighbor bit lookups along each axis (16x16x16 per chunk).
    for (var axis = 0; axis < 3; axis++) {
      final chunkBaseU =
          (axis == 0
              ? cy
              : axis == 1
              ? cz
              : cx) <<
          4;
      final chunkBaseV =
          (axis == 0
              ? cz
              : axis == 1
              ? cx
              : cy) <<
          4;
      final chunkBaseP =
          (axis == 0
              ? cx
              : axis == 1
              ? cy
              : cz) <<
          4;

      for (final sign in const [-1, 1]) {
        final neighborChunk = switch (axis) {
          0 => grid.chunkAt(cx + sign, cy, cz),
          1 => grid.chunkAt(cx, cy + sign, cz),
          _ => grid.chunkAt(cx, cy, cz + sign),
        };
        final planeOffset = sign > 0 ? 1 : 0;

        for (var p = 0; p < 16; p++) {
          final np = p + sign;
          final targetChunk = (np >= 0 && np < 16) ? chunk : neighborChunk;
          final nlp = np & 15;
          var any = 0;

          if (axis == 0) {
            // u = Y (0..15), v = Z (0..15), p = X
            for (var v = 0; v < 16; v++) {
              var exposed = 0;
              for (var u = 0; u < 16; u++) {
                final curIdx = (u << 8) | (v << 4) | p;
                if ((bits[curIdx >> 5] & (1 << (curIdx & 31))) == 0) continue;
                if (targetChunk == null) {
                  exposed |= 1 << u;
                } else {
                  final nIdx = (u << 8) | (v << 4) | nlp;
                  if ((targetChunk.bits[nIdx >> 5] & (1 << (nIdx & 31))) == 0) {
                    exposed |= 1 << u;
                  }
                }
              }
              rowMasks[v] = exposed;
              any |= exposed;
            }
          } else if (axis == 1) {
            // u = Z (0..15), v = X (0..15), p = Y
            for (var v = 0; v < 16; v++) {
              var exposed = 0;
              for (var u = 0; u < 16; u++) {
                final curIdx = (p << 8) | (u << 4) | v;
                if ((bits[curIdx >> 5] & (1 << (curIdx & 31))) == 0) continue;
                if (targetChunk == null) {
                  exposed |= 1 << u;
                } else {
                  final nIdx = (nlp << 8) | (u << 4) | v;
                  if ((targetChunk.bits[nIdx >> 5] & (1 << (nIdx & 31))) == 0) {
                    exposed |= 1 << u;
                  }
                }
              }
              rowMasks[v] = exposed;
              any |= exposed;
            }
          } else {
            // u = X (0..15), v = Y (0..15), p = Z
            for (var v = 0; v < 16; v++) {
              final curHalf = (v << 3) | (p >> 1);
              final cur16 = (p.isEven ? bits[curHalf] : (bits[curHalf] >>> 16)) & 0xFFFF;
              if (cur16 == 0) {
                rowMasks[v] = 0;
                continue;
              }
              var n16 = 0;
              if (targetChunk != null) {
                final nHalf = (v << 3) | (nlp >> 1);
                n16 = (nlp.isEven ? targetChunk.bits[nHalf] : (targetChunk.bits[nHalf] >>> 16)) & 0xFFFF;
              }
              final exposed = cur16 & ~n16;
              rowMasks[v] = exposed;
              any |= exposed;
            }
          }

          if (any == 0) continue;
          final slice = slices.putIfAbsent((axis, sign, chunkBaseP + p + planeOffset), () => []);
          for (var j = 0; j < 16; j++) {
            while (rowMasks[j] != 0) {
              final rowBits = rowMasks[j];
              final i = ctz32(rowBits);
              final shifted = rowBits >>> i;
              final inv = (~shifted).toUnsigned(16);
              final w = inv == 0 ? 16 - i : ctz32(inv);
              final bitMask = ((1 << w) - 1) << i;
              var h = 1;
              while (j + h < 16 && (rowMasks[j + h] & bitMask) == bitMask) {
                h++;
              }
              slice.add((u: chunkBaseU + i, v: chunkBaseV + j, w: w, h: h));
              final clear = ~bitMask;
              for (var y = 0; y < h; y++) {
                rowMasks[j + y] &= clear;
              }
            }
          }
        }
      }
    }
  }

  // Merge adjacent chunk-boundary strips first along U, then along V.
  final result = <VoxelMaskFace>[];
  for (final entry in slices.entries) {
    final (axis, sign, plane) = entry.key;
    final rects = entry.value;
    if (rects.length == 1) {
      final r = rects[0];
      result.add((axis: axis, sign: sign, plane: plane, u: r.u, v: r.v, width: r.w, height: r.h));
      continue;
    }

    // Horizontal stitch across chunk borders.
    rects.sort((a, b) {
      final c1 = a.v.compareTo(b.v);
      if (c1 != 0) return c1;
      final c2 = a.h.compareTo(b.h);
      return c2 != 0 ? c2 : a.u.compareTo(b.u);
    });
    final horiz = <({int u, int v, int w, int h})>[];
    for (final r in rects) {
      if (horiz.isNotEmpty) {
        final prev = horiz.last;
        if (prev.v == r.v && prev.h == r.h && prev.u + prev.w == r.u) {
          horiz[horiz.length - 1] = (u: prev.u, v: prev.v, w: prev.w + r.w, h: prev.h);
          continue;
        }
      }
      horiz.add(r);
    }

    // Vertical stitch across chunk borders.
    horiz.sort((a, b) {
      final c1 = a.u.compareTo(b.u);
      if (c1 != 0) return c1;
      final c2 = a.w.compareTo(b.w);
      return c2 != 0 ? c2 : a.v.compareTo(b.v);
    });
    var sliceAdded = 0;
    for (final r in horiz) {
      if (sliceAdded > 0) {
        final prev = result.last;
        if (prev.axis == axis &&
            prev.sign == sign &&
            prev.plane == plane &&
            prev.u == r.u &&
            prev.width == r.w &&
            prev.v + prev.height == r.v) {
          result[result.length - 1] = (
            axis: axis,
            sign: sign,
            plane: plane,
            u: prev.u,
            v: prev.v,
            width: prev.width,
            height: prev.height + r.h,
          );
          continue;
        }
      }
      result.add((axis: axis, sign: sign, plane: plane, u: r.u, v: r.v, width: r.w, height: r.h));
      sliceAdded++;
    }
  }
  return List.unmodifiable(result);
}
