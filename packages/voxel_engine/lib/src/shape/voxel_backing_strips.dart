import 'voxel_backing_junction.dart';

/// A diagonal rectangular hull facet, with its original outward winding.
/// Only a complete pair of triangles may be stretched across adjacent spans.
class BackingStrip {
  const BackingStrip(this.axis, this.first, this.second, this.originalFirst, this.originalSecond, this.sourceMask);
  final int axis;
  final int sourceMask;
  final BackingJunctionTriangle first, second, originalFirst, originalSecond;
  int get code => first.a | (first.b << 3) | (first.c << 6);
}

final _cache = <int, List<BackingStrip>>{};

List<BackingStrip> backingStrips(int mask) => _cache.putIfAbsent(mask, () {
  final triangles = backingJunctionTemplate(mask)?.triangles ?? const [];
  final result = <BackingStrip>[];
  final used = <int>{};
  List<int> normal(BackingJunctionTriangle t) {
    final ab = [for (var i = 0; i < 3; i++) ((t.b >> i) & 1) - ((t.a >> i) & 1)];
    final ac = [for (var i = 0; i < 3; i++) ((t.c >> i) & 1) - ((t.a >> i) & 1)];
    return [ab[1] * ac[2] - ab[2] * ac[1], ab[2] * ac[0] - ab[0] * ac[2], ab[0] * ac[1] - ab[1] * ac[0]];
  }

  for (var i = 0; i < triangles.length; i++) {
    if (used.contains(i)) continue;
    final t = triangles[i], n = normal(triangles[i]);
    // Two nonzero normal components identify a diagonal extrusion plane.
    if (n.where((v) => v != 0).length != 2) continue;
    final axis = n.indexOf(0), bit = 1 << axis;
    for (var j = i + 1; j < triangles.length; j++) {
      if (used.contains(j)) continue;
      final other = triangles[j], m = normal(triangles[j]);
      if (n[0] != m[0] || n[1] != m[1] || n[2] != m[2]) continue;
      final corners = {t.a, t.b, t.c, other.a, other.b, other.c};
      if (corners.length != 4 || !corners.every((c) => corners.contains(c ^ bit))) {
        continue;
      }
      final low = corners.where((c) => c & bit == 0).toList()..sort();
      var a = low[0], b = low[1], c = low[1] | bit, d = low[0] | bit;
      final candidate = (a: a, b: b, c: c);
      final cn = normal(candidate);
      if (cn[0] != n[0] || cn[1] != n[1] || cn[2] != n[2]) {
        final swap = b;
        b = d;
        d = swap;
      }
      result.add(BackingStrip(axis, (a: a, b: b, c: c), (a: a, b: c, c: d), t, other, (1 << i) | (1 << j)));
      used.add(i);
      used.add(j);
      break;
    }
  }
  return List<BackingStrip>.unmodifiable(result);
});
