import 'package:vector_math/vector_math.dart';

/// Immutable 3D integer cell coordinate. Value-equal, so it keys maps and sets.
final class IVec3 {
  /// Cell at ([x], [y], [z]).
  const IVec3(this.x, this.y, this.z);

  /// Cell holding [v], rounding each coordinate toward negative infinity.
  factory IVec3.floor(Vector3 v) => IVec3(v.x.floor(), v.y.floor(), v.z.floor());

  /// Origin cell `(0, 0, 0)`.
  static const IVec3 zero = IVec3(0, 0, 0);

  /// Unit step toward `+Y`.
  static const IVec3 up = IVec3(0, 1, 0);

  /// Unit step toward `-Y`.
  static const IVec3 down = IVec3(0, -1, 0);

  /// Unit step toward `-X`.
  static const IVec3 left = IVec3(-1, 0, 0);

  /// Unit step toward `+X`.
  static const IVec3 right = IVec3(1, 0, 0);

  /// Unit step toward `-Z`.
  static const IVec3 forward = IVec3(0, 0, -1);

  /// Unit step toward `+Z`.
  static const IVec3 back = IVec3(0, 0, 1);

  /// Four horizontal face-adjacent unit offsets (-X, +X, -Z, +Z).
  static const List<IVec3> sides = [left, right, forward, back];

  /// Six face-adjacent unit offsets (+Y, -Y, +X, -X, +Z, -Z).
  static const List<IVec3> sixDirections = [
    IVec3(0, 1, 0),
    IVec3(0, -1, 0),
    IVec3(1, 0, 0),
    IVec3(-1, 0, 0),
    IVec3(0, 0, 1),
    IVec3(0, 0, -1),
  ];

  /// Four horizontal face-adjacent unit offsets (+X, -X, +Z, -Z).
  static const List<IVec3> fourHorizontal = [IVec3(1, 0, 0), IVec3(-1, 0, 0), IVec3(0, 0, 1), IVec3(0, 0, -1)];

  /// X coordinate in integer cells.
  final int x;

  /// Y coordinate in integer cells.
  final int y;

  /// Z coordinate in integer cells.
  final int z;

  /// Returns the component-wise sum of this vector and [other].
  IVec3 operator +(IVec3 other) => IVec3(x + other.x, y + other.y, z + other.z);

  /// Returns the component-wise difference between this vector and [other].
  IVec3 operator -(IVec3 other) => IVec3(x - other.x, y - other.y, z - other.z);

  /// Returns this vector scaled component-wise by [k].
  IVec3 operator *(int k) => IVec3(x * k, y * k, z * k);

  /// Euclidean length from `(0, 0, 0)`.
  double get length => toVector3().length;

  /// Min corner as a [Vector3].
  Vector3 toVector3() => Vector3(x.toDouble(), y.toDouble(), z.toDouble());

  /// Center of the unit cell `(x + 0.5, y + 0.5, z + 0.5)`.
  Vector3 get centre => Vector3(x + 0.5, y + 0.5, z + 0.5);

  /// Distance from the cell's min corner to [v].
  double distanceTo(Vector3 v) => (v - toVector3()).length;

  /// JSON-safe `"x,y,z"` coordinate key.
  String get key => '$x,$y,$z';

  /// Parses `"x,y,z"` produced by [key].
  static IVec3 parse(String key) {
    final p = key.split(',');
    if (p.length != 3) throw FormatException('Expected IVec3 key "x,y,z"', key);
    return IVec3(int.parse(p[0]), int.parse(p[1]), int.parse(p[2]));
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is IVec3 && x == other.x && y == other.y && z == other.z);

  @override
  int get hashCode => Object.hash(x, y, z);

  @override
  String toString() => 'IVec3($x, $y, $z)';
}
