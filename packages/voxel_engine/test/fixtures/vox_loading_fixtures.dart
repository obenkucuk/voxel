// Small import-contract fixtures, shared by the native baseline/prototype audit.
import 'dart:convert';
import 'dart:typed_data';

Uint8List _words(List<int> values) {
  final b = ByteData(values.length * 4);
  for (var i = 0; i < values.length; i++) {
    b.setInt32(i * 4, values[i], Endian.little);
  }
  return b.buffer.asUint8List();
}

List<int> _text(String s) => [
  ..._words([utf8.encode(s).length]),
  ...utf8.encode(s),
];
List<int> _dict(Map<String, String> values) => [
  ..._words([values.length]),
  for (final e in values.entries) ...[..._text(e.key), ..._text(e.value)],
];
List<int> _chunk(String id, List<int> bytes) => [
  ...ascii.encode(id),
  ..._words([bytes.length, 0]),
  ...bytes,
];
List<int> _part(List<int> size, List<List<int>> cells) => [
  ..._chunk('SIZE', _words(size)),
  ..._chunk('XYZI', [
    ..._words([cells.length]),
    for (final c in cells) ...c,
  ]),
];
List<int> _transform(int id, int child, Map<String, String> frame, {bool hidden = false, String? name}) =>
    _chunk('nTRN', [
      ..._words([id]),
      ..._dict({if (hidden) '_hidden': '1', '_name': ?name}),
      ..._words([child, -1, -1, 1]),
      ..._dict(frame),
    ]);
List<int> _shape(int id, int model) => _chunk('nSHP', [
  ..._words([id]),
  ..._dict({}),
  ..._words([1, model]),
  ..._dict({}),
]);
Uint8List _file(List<int> content) => Uint8List.fromList([
  ...ascii.encode('VOX '),
  ..._words([150]),
  ...ascii.encode('MAIN'),
  ..._words([0, content.length]),
  ...content,
]);
List<int> _palette() =>
    _chunk('RGBA', [255, 0, 0, 255, 0, 0, 255, 255, 255, 0, 0, 1, 0, 255, 0, 0, ...List<int>.filled((256 - 4) * 4, 0)]);

Map<String, Uint8List> voxLoadingFixtures({bool includeMalformed = true}) {
  final sparse = [
    for (var i = 31; i >= 0; i--) [i % 4, (i ~/ 4) % 4, i ~/ 16, (i % 3) + 1],
  ];
  final part = _part(
    [2, 2, 2],
    [
      [0, 0, 0, 1],
      [1, 1, 1, 2],
      [1, 0, 1, 3],
    ],
  );
  final fixtures = <String, Uint8List>{
    'sparse-order': _file([
      ..._part([4, 4, 2], sparse),
      ..._palette(),
    ]),
    'duplicate-alias-alpha': _file([
      ..._part(
        [2, 2, 2],
        [
          [1, 1, 1, 1],
          [1, 1, 1, 2],
          [1, 1, 1, 3],
          [0, 0, 0, 4],
          [0, 1, 0, 1],
        ],
      ),
      ..._palette(),
    ]),
    'dense-reversed': _file([
      ..._part(
        [16, 16, 16],
        [
          for (var i = 4095; i >= 0; i--) [i & 15, (i >> 4) & 15, i >> 8, (i % 3) + 1],
        ],
      ),
      ..._palette(),
    ]),
    'overlap-rotation-hidden': _file([
      ...part,
      ..._part(
        [1, 1, 1],
        [
          [0, 0, 0, 2],
        ],
      ),
      ..._chunk('nGRP', [
        ..._words([0]),
        ..._dict({}),
        ..._words([3, 1, 2, 3]),
      ]),
      ..._transform(1, 4, {'_t': '-5 3 7', '_r': '17'}),
      ..._shape(4, 0),
      ..._transform(2, 5, {'_t': '-5 3 7'}),
      ..._shape(5, 1),
      ..._transform(3, 6, {'_t': '900 900 900'}, hidden: true),
      ..._shape(6, 0),
      ..._palette(),
    ]),
    'transparent-out-of-size': _file([
      ..._part(
        [1, 1, 1],
        [
          [1, 0, 0, 4],
          [0, 0, 0, 1],
        ],
      ),
      ..._palette(),
    ]),
  };
  if (!includeMalformed) return fixtures;

  fixtures.addAll({
    'out-of-size': _file([
      ..._part(
        [1, 1, 1],
        [
          [1, 0, 0, 1],
        ],
      ),
    ]),
    'no-visible': _file([
      ..._part(
        [1, 1, 1],
        [
          [0, 0, 0, 4],
        ],
      ),
      ..._palette(),
    ]),
    'missing-node': _file([...part, ..._transform(1, 99, {})]),
    'duplicate-node': _file([
      ...part,
      ..._transform(1, 2, {}),
      ..._shape(2, 0),
      ..._transform(1, 2, {'_t': '0 1 0'}),
    ]),
    'detached-cycle': _file([...part, ..._shape(1, 0), ..._transform(2, 3, {}), ..._transform(3, 2, {})]),
    'hidden-missing-node': _file([...part, ..._shape(1, 0), ..._transform(2, 99, {}, hidden: true)]),
    'cyclic': _file([
      ...part,
      ..._chunk('nGRP', [
        ..._words([1]),
        ..._dict({}),
        ..._words([1, 1]),
      ]),
    ]),
  });
  fixtures['truncated'] = Uint8List.sublistView(fixtures['sparse-order']!, 0, 24);
  return fixtures;
}

Uint8List rotatedGateVox({bool hole = false}) => _file([
  ..._part(
    [9, 11, 7],
    [
      [8, 0, 0, 1],
    ],
  ),
  ..._part(
    [3, 1, 5],
    [
      for (var x = 0; x < 3; x++)
        for (var z = 0; z < 5; z++)
          if (!hole || x != 1 || z != 2) [x, 0, z, 2],
    ],
  ),
  ..._transform(0, 1, {'_t': '9 -7 12'}, name: 'board'),
  ..._shape(1, 0),
  ..._transform(2, 3, {'_t': '7 -7 13', '_r': '17'}, name: 'gate/rotated'),
  ..._shape(3, 1),
  ..._palette(),
]);

Uint8List hiddenSnakeTailVox() => _file([
  ..._part(
    [4, 1, 1],
    [
      [0, 0, 0, 1],
    ],
  ),
  ..._part(
    [1, 1, 1],
    [
      [0, 0, 0, 1],
    ],
  ),
  ..._transform(0, 1, {'_t': '2 0 0'}, name: 'board'),
  ..._shape(1, 0),
  ..._transform(2, 3, {'_t': '1 0 0'}, name: 'snake/sample/0'),
  ..._shape(3, 1),
  ..._transform(4, 5, {'_t': '2 0 0'}, name: 'snake/sample/1'),
  ..._shape(5, 1),
  ..._transform(6, 7, {'_t': '3 0 0'}, name: 'snake/sample/2', hidden: true),
  ..._shape(7, 1),
]);
