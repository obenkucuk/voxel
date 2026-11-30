import 'dart:math' as math;
import 'dart:typed_data';

import '../../core/angles.dart';
import '../../core/chunk_size.dart';
import '../../streaming/chunk_worker_config.dart';

import '../core/chunk_writer.dart';
import '../core/world_math.dart';
import '../features/cave_carver.dart';
import '../features/ore_table.dart';
import '../features/scatter_grid.dart';
import '../features/structure_grid.dart';
import '../features/tree_canvas.dart';
import '../features/tree_prefab_cache.dart';
import '../features/trees.dart';
import '../noise/fast_noise_lite.dart';
import 'structure_site.dart';
import 'world_gen_spec.dart';

/// A structure placed in the world: what [SpecGenerator.structuresNear]
/// answers.
typedef PlacedStructure = ({String name, int x, int y, int z});

/// A [WorldGenSpec] compiled for one seed against one game's block ids: the
/// [ChunkGenerator] the worker isolates run, and the queries a game asks of
/// its terrain (a spawn point, the biome under the player, the structures on
/// the map). Pure in (seed, position), so every isolate agrees.
final class SpecGenerator implements ChunkGenerator {
  /// The generator of [spec] for [seed]; throws [ArgumentError] when [ids]
  /// lacks a block the spec names or the spec has no land biome.
  factory SpecGenerator(WorldGenSpec spec, Map<String, int> ids, int seed) {
    if (spec.biomes.isEmpty) throw ArgumentError.value(spec.biomes, 'biomes', 'a world needs at least one land biome');
    final cavern = spec.cavern;
    if (cavern != null) {
      if (spec.caves.enabled) throw ArgumentError.value(spec.caves, 'caves', 'a cavern is open already: CaveSpec.none');
      for (final b in spec.allBiomes) {
        if (b.flats != null) throw ArgumentError.value(b.name, 'biomes', 'a cavern presses no flats');
        if (b.trees.isNotEmpty) throw ArgumentError.value(b.name, 'biomes', 'a cavern grows no trees');
        if (b.pools != null) throw ArgumentError.value(b.name, 'biomes', 'a cavern holds no pools');
        if (b.plants.any((p) => p.spread != 0 || p.byWater)) {
          throw ArgumentError.value(b.name, 'biomes', 'a cavern\'s plants neither spread nor seek water');
        }
      }
      if (cavern.roof >= ChunkSize.sizeY - 1) {
        throw ArgumentError.value(cavern.roof, 'cavern.roof', 'the roof must be under the top of the world');
      }
    }

    int resolveId(String name) {
      final id = ids[name];
      if (id == null) throw ArgumentError.value(name, 'block', 'not in the game\'s block ids');
      return id;
    }

    for (final name in spec.blockNames) {
      resolveId(name);
    }
    final stone = resolveId(spec.stone);
    final water = resolveId(spec.water);
    final bedrock = spec.bedrock == null ? stone : resolveId(spec.bedrock!);
    final rock = Uint8List(ChunkSize.sizeY);
    for (var y = 0; y < ChunkSize.sizeY; y++) {
      rock[y] = stone;
      for (final s in spec.strata) {
        if (y < s.belowY) {
          rock[y] = resolveId(s.block);
          break;
        }
      }
    }
    for (final b in [...spec.shores, ?spec.ocean, ?spec.beach]) {
      if (b.flats != null) throw ArgumentError.value(b.name, 'flats', 'only a land biome presses its ground flat');
    }

    final biomeByIndex = <_Biome>[];
    _Biome compileBiome(Biome b) {
      final pools = b.pools;
      final compiled = _Biome(
        b,
        index: biomeByIndex.length,
        top: resolveId(b.top),
        under: resolveId(b.under),
        ice: b.ice == null ? 0 : resolveId(b.ice!),
        trees: [
          for (final t in b.trees)
            () {
              final blocks = TreeBlocks(
                log: resolveId(t.log),
                leaves: resolveId(t.leaves),
                vines: t.vines == null ? 0 : resolveId(t.vines!),
              );
              return (spec: t, blocks: blocks, palette: <int>[0, blocks.log, blocks.leaves, blocks.vines]);
            }(),
        ],
        plants: [for (final p in b.plants) (spec: p, block: resolveId(p.block))],
        covers: [for (final c in b.covers) (spec: c, block: resolveId(c.block))],
        pools: pools == null
            ? null
            : (spec: pools, bed: resolveId(pools.bed), noise: simplexNoise(seed ^ 0x89ABCDE, 0.09 / pools.scale, 1)),
      );
      biomeByIndex.add(compiled);
      return compiled;
    }

    final land = [for (final b in spec.biomes) compileBiome(b)];
    final plaza = spec.plaza;
    _Biome? plazaBiome;
    if (plaza != null) {
      if (cavern != null) throw ArgumentError.value(plaza, 'plaza', 'a cavern has no ground to press flat');
      final i = spec.biomes.indexWhere((b) => b.name == plaza.biome);
      if (i < 0) throw ArgumentError.value(plaza.biome, 'plaza', 'not one of the land biomes');
      plazaBiome = land[i];
    }
    final flats = [
      for (final b in land)
        if (b.spec.flats != null) b,
    ];
    final shores = [for (final b in spec.shores) compileBiome(b)];
    final ocean = spec.ocean == null ? null : compileBiome(spec.ocean!);
    final beach = spec.beach == null ? null : compileBiome(spec.beach!);
    var upTo = 0;
    final ores = OreTable([
      for (final o in spec.ores) OreVein(resolveId(o.block), belowY: o.belowY, upTo: upTo += (o.share * 10000).round()),
    ]);
    final lava = spec.caves.lava == null ? 0 : resolveId(spec.caves.lava!);
    final rockLut = Uint8List(256)..[stone] = 1;
    for (final s in spec.strata) {
      rockLut[resolveId(s.block)] = 1;
    }
    for (final o in spec.ores) {
      rockLut[resolveId(o.block)] = 1;
    }
    final liquidLut = Uint8List(256)..[water] = 1;
    if (lava != 0) liquidLut[lava] = 1;
    final allCompiled = [...land, ...shores, ?ocean, ?beach];
    final spreads = allCompiled.any((b) => b.plants.any((p) => p.spec.spread != 0));
    final softLut = Uint8List(256);
    for (final b in allCompiled) {
      for (final t in b.trees) {
        softLut[t.blocks.leaves] = 1;
        if (t.blocks.vines != 0) softLut[t.blocks.vines] = 1;
      }
    }
    final structures = <({StructureSpec spec, StructureGrid grid})>[];
    final byName = <String, StructureSpec>{};
    for (var i = 0; i < spec.structures.length; i++) {
      final s = spec.structures[i];
      final grid = StructureGrid(
        regionChunks: s.regionChunks,
        primeX: 7919 + i * 104,
        salt: 200 + i,
        primeZ: 104729 + i * 97,
      );
      assert(s.structure.radius < grid.span ~/ 2, 'structure ${s.name} reaches past its region');
      if (byName.containsKey(s.name)) throw ArgumentError.value(s.name, 'structures', 'two structures share a name');
      structures.add((spec: s, grid: grid));
      byName[s.name] = s;
    }
    final t = spec.terrain;
    final caves = CaveCarver(
      cave: simplexNoise(seed ^ 0x6789ABC, 0.050, 2),
      cavern: simplexNoise(seed ^ 0x789ABCD, 0.020, 2),
      seaLevel: spec.seaLevel,
    );
    var hangUpTo = 0;
    final hangs = [
      for (final p in cavern?.hangs ?? const <Plant>[])
        (block: resolveId(p.block), upTo: hangUpTo += p.perMille, height: p.height),
    ];
    final slab = cavern == null ? null : simplexNoise(seed ^ 0x0A1B2C3, 0.030 / cavern.scale, 2);

    return SpecGenerator._(
      spec: spec,
      ids: ids,
      seed: seed,
      water: water,
      bedrock: bedrock,
      lava: lava,
      rock: rock,
      rockLut: rockLut,
      liquidLut: liquidLut,
      softLut: softLut,
      spreads: spreads,
      land: land,
      shores: shores,
      flats: flats,
      plazaBiome: plazaBiome ?? land.first,
      ocean: ocean,
      beach: beach,
      ores: ores,
      caves: caves,
      cavesGrid: caves.createChunkGrid(),
      biomeByIndex: biomeByIndex,
      continental: simplexNoise(seed, 0.0016 / t.scale, 3),
      hills: simplexNoise(seed ^ 0x1234567, 0.0055 / t.scale, 3),
      mountainMask: simplexNoise(seed ^ 0x2345678, 0.0028 / t.scale, 2),
      ridge: simplexNoise(seed ^ 0x3456789, 0.014 / t.scale, 3, FractalType.ridged),
      temperature: simplexNoise(seed ^ 0x456789A, 0.0020 / t.scale, 2),
      humidity: simplexNoise(seed ^ 0x56789AB, 0.0024 / t.scale, 2),
      river: simplexNoise(seed ^ 0x9ABCDEF, 0.0030 / t.scale, 2),
      slab: slab,
      hangs: hangs,
      structures: structures,
      byName: byName,
    );
  }

  SpecGenerator._({
    required this.spec,
    required this._ids,
    required this.seed,
    required this._water,
    required this._bedrock,
    required this._lava,
    required this._rock,
    required this._rockLut,
    required this._liquidLut,
    required this._softLut,
    required this._spreads,
    required this._land,
    required this._shores,
    required this._flats,
    required this._plazaBiome,
    required this._ocean,
    required this._beach,
    required this._ores,
    required this._caves,
    required this._cavesGrid,
    required this._biomeByIndex,
    required this._continental,
    required this._hills,
    required this._mountainMask,
    required this._ridge,
    required this._temperature,
    required this._humidity,
    required this._river,
    required this._slab,
    required this._hangs,
    required this._structures,
    required this._byName,
  }) {
    _canvas = TreeCanvas(isSoft: _isSoftBlock, groundAt: surfaceHeight, floorY: spec.seaLevel, hash: hash);
    _columns = _Columns(this);
  }

  /// What is generated.
  final WorldGenSpec spec;

  /// The world seed.
  final int seed;

  final Map<String, int> _ids;
  final int _water, _bedrock, _lava;
  final Uint8List _rock;
  final Uint8List _rockLut, _liquidLut, _softLut;
  final bool _spreads;
  final List<_Biome> _land, _shores;

  /// The land biomes that press their ground flat, in order.
  final List<_Biome> _flats;

  /// The biome the plaza wears (`WorldGenSpec.plaza`).
  final _Biome _plazaBiome;
  final _Biome? _ocean, _beach;
  final OreTable _ores;
  late final TreeCanvas _canvas;
  final TreePrefabCache _treePrefabs = TreePrefabCache();
  final CaveCarver _caves;
  final CaveChunkGrid _cavesGrid;
  late final _Columns _columns;
  final List<_Biome> _biomeByIndex;
  static const int _colCacheSize = 4096;
  static const int _colCacheMask = _colCacheSize - 1;
  final Int32List _colX = Int32List(_colCacheSize);
  final Int32List _colZ = Int32List(_colCacheSize);
  final Int32List _colPacked = Int32List(_colCacheSize);
  final Uint8List _colValid = Uint8List(_colCacheSize);
  final FastNoiseLite _continental, _hills, _mountainMask, _ridge, _temperature, _humidity, _river;
  final FastNoiseLite? _slab;
  final List<({int block, int upTo, int height})> _hangs;
  final List<({StructureSpec spec, StructureGrid grid})> _structures;
  final Map<String, StructureSpec> _byName;

  bool _isRockBlock(int id) => _rockLut[id] != 0;
  bool _isLiquidBlock(int id) => _liquidLut[id] != 0;
  bool _isSoftBlock(int id) => _softLut[id] != 0;

  /// Structure candidates already rolled, by structure and region: a site
  /// checks every earlier structure's around it, and every chunk asks again.
  /// Cleared when it grows past [_candidatesKept].
  final Map<(int, int, int), PlacedStructure?> _candidates = {};
  static const int _candidatesKept = 4096;

  static const ScatterGrid _treeGrid = ScatterGrid(patch: 7, inset: 2, salt: 91);

  /// The four neighbours of a column, in the order a plant spreads.
  static const List<(int, int)> _sides = [(1, 0), (0, 1), (-1, 0), (0, -1)];

  /// How far outside a chunk a tree may stand and still reach into it.
  static const int _treeReach = 6;

  int _id(String name) {
    final id = _ids[name];
    if (id == null) throw ArgumentError.value(name, 'block', 'not in the game\'s block ids');
    return id;
  }

  /// The world's positional hash under [seed].
  int hash(int x, int y, int z) => worldHash(seed, x, y, z);

  /// The rolls of the structure at [site], the same its drawing took
  /// (`StructureSite.roll`): what a plan of it (`DungeonPlan.of`,
  /// `MinePlan.of`) is computed from.
  int Function(int salt) rollOf(PlacedStructure site) =>
      (salt) => worldHash(seed, site.x, salt, site.z);

  /// The first air cell above the ground of column ([x], [z]). In a cavern,
  /// the lowest floor above the sea: the first open cell over rock there, or
  /// just above the sea when the column has none.
  int surfaceHeight(int x, int z) {
    if (spec.cavern != null) return _cavernFloor(_cavernColumn(x, z, List<bool>.filled(ChunkSize.sizeY, false)));
    return _column(x, z) & 0x3FF;
  }

  int _column(int x, int z) {
    final slot = ((x * 73856093) ^ (z * 19349663)) & _colCacheMask;
    if (_colValid[slot] != 0 && _colX[slot] == x && _colZ[slot] == z) {
      return _colPacked[slot];
    }
    final xd = x.toDouble(), zd = z.toDouble();
    double? temp;
    double? hum;
    double tempOf() => temp ??= _temperature.getNoise2(xd, zd);
    double humOf() => hum ??= _humidity.getNoise2(xd, zd);

    final plaza = spec.plaza;
    final int h;
    if (plaza == null) {
      h = _groundHeightWith(x, z, xd, zd, tempOf, humOf);
    } else {
      final d = plaza.distanceTo(x, z);
      if (d == 0) {
        h = plaza.height;
      } else if (d >= plaza.blend) {
        h = _groundHeightWith(x, z, xd, zd, tempOf, humOf);
      } else {
        final ease = smoothstep(0.0, plaza.blend.toDouble(), d.toDouble());
        final rawH = _groundHeightWith(x, z, xd, zd, tempOf, humOf).toDouble();
        h = lerpd(plaza.height.toDouble(), rawH, ease).round();
      }
    }
    final biome = _biomeForWith(x, z, h, tempOf, humOf);
    final packed = (biome.index << 10) | (h & 0x3FF);
    _colValid[slot] = 1;
    _colX[slot] = x;
    _colZ[slot] = z;
    _colPacked[slot] = packed;
    return packed;
  }

  /// The surface height of open-sky column ([x], [z]) with no plaza.
  int _groundHeightWith(int x, int z, double xd, double zd, double Function() tempOf, double Function() humOf) {
    final t = spec.terrain;
    final flat = t.flatHeight;
    if (flat != null) return flat;
    final land = smoothstep(-0.35, 0.15, _continental.getNoise2(xd, zd));
    var h = lerpd(t.lowland, t.highland, land);
    h += _hills.getNoise2(xd, zd) * (t.coastHills + (t.hills - t.coastHills) * land);
    final m = math.max(0.0, _mountainMask.getNoise2(xd, zd) - 0.25) / 0.75 * land;
    if (m > 0) h += m * (t.mountainBase + (_ridge.getNoise2(xd, zd) + 1.0) * 0.5 * t.mountainRidge);
    if (t.rivers) {
      final sea = spec.seaLevel;
      final rv = _river.getNoise2(xd, zd).abs();
      if (rv < 0.045 && h > sea - 3 && h < sea + 34) {
        final k = rv / 0.045;
        h = lerpd(sea - 3 + k * k * 2.0, h, k * k * k);
      }
    }
    if (_flats.isNotEmpty) h = _flatten(x, z, h, tempOf, humOf);
    return _clampHeight(h);
  }

  static int _clampHeight(double h) => h.toInt().clamp(6, ChunkSize.sizeY - 6);

  /// Ground [h] of column ([x], [z]) pressed by the first biome of [_flats]
  /// that would grow on it pressed, or [h] as it stands.
  double _flatten(int x, int z, double h, double Function() tempOf, double Function() humOf) {
    final sea = spec.seaLevel;
    for (final b in _flats) {
      final f = b.spec.flats!;
      if (h < sea + 1 || h >= sea + f.reach) continue;
      final flat = sea + f.height + (h - sea - f.height) * f.keep;
      if (identical(_biomeForWith(x, z, _clampHeight(flat), tempOf, humOf), b)) return flat;
    }
    return h;
  }

  _Biome _biomeFor(int x, int z, int h) {
    final xd = x.toDouble(), zd = z.toDouble();
    return _biomeForWith(x, z, h, () => _temperature.getNoise2(xd, zd), () => _humidity.getNoise2(xd, zd));
  }

  _Biome _biomeForWith(int x, int z, int h, double Function() tempOf, double Function() humOf) {
    if (spec.plaza?.contains(x, z) ?? false) return _plazaBiome;
    final sea = spec.seaLevel;
    if (h < sea - 2 && _ocean != null) return _ocean;
    final shore = h <= sea + 1;
    if (shore && _shores.isEmpty && _beach != null) return _beach;
    final t = tempOf() - math.max(0, h - 72) / 50.0;
    final hum = humOf();
    if (shore) {
      for (final b in _shores) {
        if (b.spec.climate.contains(t, hum, h)) return b;
      }
      if (_beach != null) return _beach;
    }
    for (final b in _land) {
      if (b.spec.climate.contains(t, hum, h)) return b;
    }
    return _land.last;
  }

  /// The biome of column ([x], [z]).
  Biome biomeAt(int x, int z) {
    if (spec.cavern != null) return _biomeFor(x, z, surfaceHeight(x, z)).spec;
    return _biomeByIndex[_column(x, z) >> 10].spec;
  }

  /// Whether the rock at ([x], [y], [z]) is carved into a cave.
  bool isCave(int x, int y, int z) => spec.caves.enabled && _carved(x, y, z, surfaceHeight(x, z));

  /// The cave noise's say on ([x], [y], [z]) under surface [h], none near the
  /// plaza.
  bool _carved(int x, int y, int z, int h) {
    final plaza = spec.plaza;
    if (plaza != null && plaza.contains(x, z, plaza.clearing)) return false;
    return _caves.carved(x, y, z, h);
  }

  /// The structure of the spec named [name]; throws [ArgumentError] for none.
  StructureSpec structureNamed(String name) =>
      _byName[name] ?? (throw ArgumentError.value(name, 'name', 'no such structure'));

  /// The structures whose regions touch chunk ([chunkX], [chunkZ]).
  List<PlacedStructure> structuresNear(int chunkX, int chunkZ) => [
    for (var i = 0; i < _structures.length; i++)
      for (final (rx, rz) in _structures[i].grid.around(chunkX, chunkZ)) ?_site(i, rx, rz),
  ];

  /// Structure [i]'s site in region ([rx], [rz]), or null: none rolled there,
  /// or one within reach of an earlier structure's candidate.
  PlacedStructure? _site(int i, int rx, int rz) {
    final site = _candidate(i, rx, rz);
    if (site == null) return null;
    final reach = _structures[i].spec.structure.radius;
    for (var j = 0; j < i; j++) {
      final other = _structures[j];
      final d = reach + other.spec.structure.radius;
      final span = other.grid.span;
      for (var oz = floorDiv(site.z - d, span); oz <= floorDiv(site.z + d, span); oz++) {
        for (var ox = floorDiv(site.x - d, span); ox <= floorDiv(site.x + d, span); ox++) {
          final o = _candidate(j, ox, oz);
          if (o != null && (o.x - site.x).abs() <= d && (o.z - site.z).abs() <= d) return null;
        }
      }
    }
    return site;
  }

  /// Structure [i]'s candidate in region ([rx], [rz]): rolled by the region's
  /// hash, on land, on one of its biomes; earlier structures not asked.
  PlacedStructure? _candidate(int i, int rx, int rz) {
    final key = (i, rx, rz);
    if (_candidates.containsKey(key)) return _candidates[key];
    if (_candidates.length >= _candidatesKept) _candidates.clear();
    return _candidates[key] = _roll(_structures[i].spec, _structures[i].grid, rx, rz);
  }

  PlacedStructure? _roll(StructureSpec s, StructureGrid grid, int rx, int rz) {
    final h = grid.hashOf(seed, rx, rz);
    if ((h >> 16) % 10000 >= (s.chance * 10000).round()) return null;
    final span = grid.span;
    final margin = s.structure.radius + 1;
    final sx = rx * span + margin + h % (span - 2 * margin);
    final sz = rz * span + margin + (h >> 8) % (span - 2 * margin);
    final plaza = spec.plaza;
    if (plaza != null && plaza.contains(sx, sz, plaza.structureClearing)) return null;
    final surface = surfaceHeight(sx, sz);
    if (surface <= spec.seaLevel + 1) return null;
    final allowed = s.biomes;
    if (allowed != null && !allowed.contains(_biomeFor(sx, sz, surface).spec.name)) return null;
    return (name: s.name, x: sx, y: surface - s.structure.depth, z: sz);
  }

  /// Whether ([x], [y], [z]) of a cavern is open: between floor and roof,
  /// where the noise is over the threshold, the slab kept solid near both.
  bool _cavernOpen(int x, int y, int z) {
    final c = spec.cavern!;
    if (y <= c.floor || y >= c.roof) return false;
    final n = _slab!.getNoise3(x.toDouble(), y * 1.4, z.toDouble());
    var edge = 0.0;
    if (y < c.floor + 6) edge = (c.floor + 6 - y) / 6.0;
    if (y > c.roof - 8) edge = math.max(edge, (y - (c.roof - 8)) / 8.0);
    return n - edge * 0.6 > c.threshold;
  }

  /// Fills [open] with which cells of cavern column ([x], [z]) are open.
  List<bool> _cavernColumn(int x, int z, List<bool> open) {
    for (var y = 0; y < ChunkSize.sizeY; y++) {
      open[y] = _cavernOpen(x, y, z);
    }
    return open;
  }

  /// The lowest floor above the sea in a cavern column [open].
  int _cavernFloor(List<bool> open) {
    final c = spec.cavern!;
    for (var y = math.max(spec.seaLevel + 1, c.floor + 1); y < c.roof; y++) {
      if (open[y] && !open[y - 1]) return y;
    }
    return spec.seaLevel + 1;
  }

  /// [dimension] is a router's (`DimensionGenerator`): one spec is one
  /// dimension.
  @override
  Uint8List generateIn(int chunkX, int chunkZ, int dimension) {
    final blocks = Uint8List(ChunkSize.volume);
    final w = ChunkWriter(blocks, chunkX, chunkZ);
    if (spec.cavern != null) {
      _cavern(w);
    } else {
      final columns = _columns..reset(w.ox, w.oz);
      _surface(w, columns);
      _decorate(w, columns, structuresNear(chunkX, chunkZ));
    }
    for (var i = 0; i < _structures.length; i++) {
      final s = _structures[i];
      for (final (rx, rz) in s.grid.around(chunkX, chunkZ)) {
        final site = _site(i, rx, rz);
        if (site == null) continue;
        s.spec.structure.build(
          StructureSite(
            name: site.name,
            x: site.x,
            y: site.y,
            z: site.z,
            seed: seed,
            writer: w,
            block: _id,
            surfaceAt: surfaceHeight,
            isRock: _isRockBlock,
            isLiquid: _isLiquidBlock,
          ),
        );
      }
    }
    return blocks;
  }

  /// The columns of a cavern: bedrock at y 0, the floor and the roof, rock
  /// and its ores between, the sea in the open cells up to its level, each
  /// floor its biome's top over its under, with its plants, and what hangs
  /// from the ceilings.
  void _cavern(ChunkWriter w) {
    final c = spec.cavern!;
    final sea = spec.seaLevel;
    final blocks = w.blocks;
    final open = List<bool>.filled(ChunkSize.sizeY, false);
    for (var z = 0; z < ChunkSize.sizeZ; z++) {
      for (var x = 0; x < ChunkSize.sizeX; x++) {
        final wx = w.ox + x, wz = w.oz + z;
        _cavernColumn(wx, wz, open);
        final biome = _biomeFor(wx, wz, _cavernFloor(open));
        for (var y = 0; y <= c.roof; y++) {
          final int id;
          if (y == 0 || y == c.floor || y == c.roof) {
            id = _bedrock;
          } else if (open[y]) {
            id = y <= sea ? _water : 0;
          } else {
            id = _ores.pick(y, hash(wx >> 1, y >> 1, wz >> 1), hash(wx, y, wz)) ?? _rock[y];
          }
          if (id != 0) blocks[ChunkSize.index(x, y, z)] = id;
        }
        for (var y = math.max(sea, c.floor + 1); y < c.roof - 1; y++) {
          if (open[y] || !open[y + 1]) continue;
          // A floor: its biome's top over its under, and maybe a plant on it.
          blocks[ChunkSize.index(x, y, z)] = _topAt(biome, wx, wz, y + 1);
          for (var k = 1; k <= biome.spec.underDepth && y - k > c.floor && !open[y - k]; k++) {
            blocks[ChunkSize.index(x, y - k, z)] = biome.under;
          }
          final roll = hash(wx, y + 7, wz);
          var upTo = 0;
          for (final p in biome.plants) {
            upTo += p.spec.perMille;
            if (roll % 1000 >= upTo) continue;
            final tall = _tall(p.spec, roll);
            for (var i = 1; i <= tall && open[y + i] && y + i < c.roof; i++) {
              blocks[ChunkSize.index(x, y + i, z)] = p.block;
            }
            break;
          }
        }
        for (var y = c.roof - 1; y > sea + 1; y--) {
          if (open[y] || !open[y - 1]) continue;
          // A ceiling: something may hang from it.
          final roll = hash(wx, y ^ 0x55, wz) % 1000;
          for (final h in _hangs) {
            if (roll >= h.upTo) continue;
            for (var i = 1; i <= h.height && open[y - i] && y - i > sea; i++) {
              blocks[ChunkSize.index(x, y - i, z)] = h.block;
            }
            break;
          }
        }
      }
    }
  }

  /// The columns of an open-sky world: bedrock, rock (by stratum) and its
  /// ores, soil, the biome's top or cover, a pool's water over its bed, the
  /// sea, and the caves carved through.
  void _surface(ChunkWriter w, _Columns columns) {
    final blocks = w.blocks;
    final sea = spec.seaLevel;
    final caves = spec.caves.enabled;
    if (caves) _cavesGrid.fillChunk(w.ox, w.oz, columns.maxInsideHeight);
    for (var z = 0; z < ChunkSize.sizeZ; z++) {
      for (var x = 0; x < ChunkSize.sizeX; x++) {
        final wx = w.ox + x, wz = w.oz + z;
        final h = columns.height(wx, wz);
        final biome = columns.biome(wx, wz);
        final pool = biome.pools != null && columns.pool(wx, wz);
        final top = pool ? _water : _topAt(biome, wx, wz, h);
        final soil = h - 1 - biome.spec.underDepth;
        final limitY = math.max(h, sea + 1);
        for (var y = 0; y < limitY; y++) {
          var id = 0;
          if (y == 0) {
            id = _bedrock;
          } else if (pool && y == h - 2) {
            id = biome.pools!.bed;
          } else if (y < soil) {
            id = _ores.pick(y, hash(wx >> 1, y >> 1, wz >> 1), hash(wx, y, wz)) ?? _rock[y];
          } else if (y < h - 1) {
            id = biome.under;
          } else if (y == h - 1) {
            id = top;
          } else if (y <= sea) {
            id = y == sea && biome.ice != 0 ? biome.ice : _water;
          }
          if (caves &&
              id != 0 &&
              id != _bedrock &&
              id != _water &&
              id != biome.ice &&
              y > 1 &&
              _cavesGrid.carvedLocal(x, y, z, h)) {
            id = y <= spec.caves.lavaBelowY ? _lava : 0;
          }
          if (id != 0) blocks[ChunkSize.index(x, y, z)] = id;
        }
      }
    }
  }

  /// The surface block of [b]'s column ([wx], [wz]) with surface height [h]:
  /// the first cover whose window holds [h] and whose roll hits, or its top.
  int _topAt(_Biome b, int wx, int wz, int h) {
    for (var i = 0; i < b.covers.length; i++) {
      final c = b.covers[i].spec;
      if ((c.minHeight != null && h < c.minHeight!) || (c.maxHeight != null && h > c.maxHeight!)) continue;
      if (c.perMille < 1000 && hash(floorDiv(wx, c.patch), 0x3C0 + i, floorDiv(wz, c.patch)) % 1000 >= c.perMille) {
        continue;
      }
      return b.covers[i].block;
    }
    return b.top;
  }

  /// Whether column ([wx], [wz]) of [columns] is a pool: its biome has pools,
  /// it stands above the sea where the pool noise runs high, no neighbour
  /// stands lower and no cave opens under the bed or beside the water.
  bool _isPool(_Columns columns, int wx, int wz) {
    final pools = columns.biome(wx, wz).pools;
    if (pools == null) return false;
    final h = columns.height(wx, wz);
    if (h <= spec.seaLevel) return false;
    if (pools.noise.getNoise2(wx.toDouble(), wz.toDouble()) <= pools.spec.threshold) return false;
    final caves = spec.caves.enabled;
    if (caves && _carved(wx, h - 2, wz, h)) return false;
    for (final (dx, dz) in _sides) {
      final nh = columns.height(wx + dx, wz + dz);
      if (nh < h) return false;
      if (caves && _carved(wx + dx, h - 1, wz + dz, nh)) return false;
    }
    return true;
  }

  /// Whether a neighbour of column ([wx], [wz]), ground [h], is water at the
  /// surface no more than a block under its ground: the sea, a river, a pool.
  bool _byWater(_Columns columns, int wx, int wz, int h) {
    final sea = spec.seaLevel;
    for (final (dx, dz) in _sides) {
      final nx = wx + dx, nz = wz + dz;
      final nh = columns.height(nx, nz);
      final water = nh <= sea ? sea : (columns.pool(nx, nz) ? nh - 1 : -1);
      if (water >= h - 2) return true;
    }
    return false;
  }

  /// Whether the ground block of column ([wx], [wz]), surface [h], is carved
  /// away to air: what `_surface` does to it, asked of the position alone.
  bool _groundGone(int wx, int h, int wz) {
    final y = h - 1;
    if (y <= 1 || !spec.caves.enabled || !_carved(wx, y, wz, h)) return false;
    return y > spec.caves.lavaBelowY || _lava == 0;
  }

  void _decorate(ChunkWriter w, _Columns columns, List<PlacedStructure> near) {
    final sea = spec.seaLevel;
    final plaza = spec.plaza;
    for (var z = -_treeReach; z < ChunkSize.sizeZ + _treeReach; z++) {
      for (var x = -_treeReach; x < ChunkSize.sizeX + _treeReach; x++) {
        final inside = x >= 0 && x < ChunkSize.sizeX && z >= 0 && z < ChunkSize.sizeZ;
        // A plant that spreads may reach in from the ring just outside.
        final plants = inside || (_spreads && x >= -1 && x <= ChunkSize.sizeX && z >= -1 && z <= ChunkSize.sizeZ);
        final wx = w.ox + x, wz = w.oz + z;
        if (plaza != null && plaza.contains(wx, wz, plaza.clearing)) continue; // nothing grows near the plaza
        final patch = _treeGrid.spotOf(seed, wx, wz);
        final tree = patch.x == wx && patch.z == wz;
        if (!plants && !tree) continue;
        final h = columns.height(wx, wz);
        if (h <= sea) continue; // nothing grows under the sea
        final biome = columns.biome(wx, wz);
        final pool = biome.pools != null && columns.pool(wx, wz);
        if (tree &&
            biome.trees.isNotEmpty &&
            patch.hash % 100 < biome.spec.treeChance &&
            !pool &&
            !(spec.caves.enabled && _carved(wx, h - 1, wz, h)) &&
            !_nearStructure(near, wx, wz)) {
          final t = _pickTree(biome, patch.hash >> 20);
          final below = t.spec.belowY;
          if (below == null || h < below) {
            final tall = t.spec.minHeight + (patch.hash >> 12) % (t.spec.maxHeight - t.spec.minHeight + 1);
            final entry = _treePrefabs.resolve(t.spec.shape, tall, patch.hash);
            if (!(wx + entry.maxDx < w.ox ||
                wx + entry.minDx >= w.ox + ChunkSize.sizeX ||
                wz + entry.maxDz < w.oz ||
                wz + entry.minDz >= w.oz + ChunkSize.sizeZ)) {
              var cliffFree = true;
              for (var bz = wz + entry.minDz; bz <= wz + entry.maxDz && cliffFree; bz++) {
                for (var bx = wx + entry.minDx; bx <= wx + entry.maxDx; bx++) {
                  if (columns.height(bx, bz) > h) {
                    cliffFree = false;
                    break;
                  }
                }
              }
              if (cliffFree) {
                w.placePrefab(entry.prefab, wx, h, wz, palette: t.palette, over: _isSoftBlock);
              } else {
                _canvas.begin(wx, h, wz);
                _drawTree(t.spec.shape, wx, h, wz, tall, patch.hash, t.blocks);
                _canvas.print(w);
              }
            }
          }
        }
        if (!plants || pool) continue; // nothing grows in a pool
        if (inside ? w.blocks[ChunkSize.index(x, h - 1, z)] == 0 : _groundGone(wx, h, wz)) continue;
        _plant(w, columns, x, h, z, wx, wz, biome);
      }
    }
  }

  /// The plant of column ([wx], [wz]), chunk-local ([x], [z]), on ground
  /// [h]: one roll, its biome's plants tried in order, a plant that seeks
  /// water skipped away from it, and a spreading one grown on the
  /// neighbours level with it too.
  void _plant(ChunkWriter w, _Columns columns, int x, int h, int z, int wx, int wz, _Biome biome) {
    final roll = hash(wx, 7, wz);
    var upTo = 0;
    for (final p in biome.plants) {
      final s = p.spec;
      if (s.byWater && !_byWater(columns, wx, wz, h)) continue;
      upTo += s.perMille;
      if (roll % 1000 >= upTo) continue;
      final tall = _tall(s, roll);
      _stand(w, x, h, z, p.block, tall);
      for (var k = 0; k < s.spread; k++) {
        if ((roll >> (14 + k)) & 1 != 0) continue;
        final (dx, dz) = _sides[k];
        final nx = wx + dx, nz = wz + dz;
        if (columns.height(nx, nz) != h || columns.pool(nx, nz) || _groundGone(nx, h, nz)) continue;
        _stand(w, x + dx, h, z + dz, p.block, tall);
      }
      break;
    }
  }

  /// How tall plant [s] stands for [roll].
  static int _tall(Plant s, int roll) =>
      s.maxHeight == s.height ? s.height : s.height + (roll >> 10) % (s.maxHeight - s.height + 1);

  /// A plant [tall] blocks high at chunk-local ([x], [h], [z]), over air or a
  /// canopy.
  void _stand(ChunkWriter w, int x, int h, int z, int block, int tall) {
    for (var i = 0; i < tall; i++) {
      w.place(x, h + i, z, block, over: _isSoftBlock);
    }
  }

  /// The tree of [b] that [roll] picks, by weight.
  static _TreeEntry _pickTree(_Biome b, int roll) {
    var r = roll % b.treeWeight;
    for (final t in b.trees) {
      r -= t.spec.weight;
      if (r < 0) return t;
    }
    throw StateError('a roll under the total weight picks a tree');
  }

  bool _nearStructure(List<PlacedStructure> near, int wx, int wz) {
    for (final s in near) {
      final clearing = _byName[s.name]!.structure.clearing;
      if (clearing == 0) continue; // dug under the trees, never through them
      final r = clearing + _treeReach;
      final dx = s.x - wx, dz = s.z - wz;
      if (dx * dx + dz * dz <= r * r) return true;
    }
    return false;
  }

  void _drawTree(TreeShape shape, int x, int y, int z, int tall, int hsh, TreeBlocks b) {
    switch (shape) {
      case TreeShape.oak:
        Trees.oak(_canvas, x, y, z, tall, hsh, b);
      case TreeShape.bigOak:
        Trees.bigOak(_canvas, x, y, z, tall, hsh, b);
      case TreeShape.spruce:
        Trees.spruce(_canvas, x, y, z, tall, b);
      case TreeShape.willow:
        Trees.willow(_canvas, x, y, z, tall, hsh, b);
      case TreeShape.jungle:
        Trees.jungle(_canvas, x, y, z, tall, hsh, b);
      case TreeShape.palm:
        Trees.palm(_canvas, x, y, z, tall, hsh, b);
    }
  }
}

typedef _TreeEntry = ({TreeSpec spec, TreeBlocks blocks, List<int> palette});

final class _Biome {
  _Biome(
    this.spec, {
    required this.index,
    required this.top,
    required this.under,
    required this.ice,
    required this.trees,
    required this.plants,
    required this.covers,
    required this.pools,
  }) : treeWeight = trees.fold(0, (sum, t) => sum + t.spec.weight);

  final Biome spec;
  final int index;
  final int top, under, ice;
  final List<_TreeEntry> trees;
  final int treeWeight;
  final List<({Plant spec, int block})> plants;
  final List<({Cover spec, int block})> covers;
  final ({Pools spec, int bed, FastNoiseLite noise})? pools;
}

/// Reusable column height/biome/pool scratch grid (`28 × 28`, covering the
/// chunk plus `_treeReach = 6`) populated via [SpecGenerator]'s 2D column cache.
final class _Columns {
  _Columns(this._g);

  static const int _ring = 6;
  static const int _sideX = ChunkSize.sizeX + 2 * _ring, _sideZ = ChunkSize.sizeZ + 2 * _ring;
  static const int _area = _sideX * _sideZ;

  final SpecGenerator _g;

  int ox = 0;
  int oz = 0;
  int maxInsideHeight = 0;

  final Int32List _heights = Int32List(_area);
  final List<_Biome?> _biomes = List<_Biome?>.filled(_area, null);

  /// 0 not asked yet, 1 dry, 2 a pool.
  final Uint8List _pools = Uint8List(_area);

  void reset(int chunkOx, int chunkOz) {
    ox = chunkOx;
    oz = chunkOz;
    maxInsideHeight = 0;
    _pools.fillRange(0, _area, 0);
    for (var z = 0; z < _sideZ; z++) {
      final wz = oz - _ring + z;
      final insideZ = z >= _ring && z < _ring + ChunkSize.sizeZ;
      final row = z * _sideX;
      for (var x = 0; x < _sideX; x++) {
        final wx = ox - _ring + x;
        final packed = _g._column(wx, wz);
        final h = packed & 0x3FF;
        final idx = row + x;
        _heights[idx] = h;
        _biomes[idx] = _g._biomeByIndex[packed >> 10];
        if (insideZ && x >= _ring && x < _ring + ChunkSize.sizeX && h > maxInsideHeight) {
          maxInsideHeight = h;
        }
      }
    }
  }

  int _index(int wx, int wz) {
    final x = wx - ox + _ring, z = wz - oz + _ring;
    if (x < 0 || x >= _sideX || z < 0 || z >= _sideZ) return -1;
    return z * _sideX + x;
  }

  /// The surface height of column ([wx], [wz]).
  int height(int wx, int wz) {
    final i = _index(wx, wz);
    return i < 0 ? _g.surfaceHeight(wx, wz) : _heights[i];
  }

  /// The biome of column ([wx], [wz]).
  _Biome biome(int wx, int wz) {
    final i = _index(wx, wz);
    return i < 0 ? _g._biomeByIndex[_g._column(wx, wz) >> 10] : _biomes[i]!;
  }

  /// Whether column ([wx], [wz]) is a pool.
  bool pool(int wx, int wz) {
    final i = _index(wx, wz);
    if (i < 0) return _g._isPool(this, wx, wz);
    if (_pools[i] == 0) _pools[i] = _g._isPool(this, wx, wz) ? 2 : 1;
    return _pools[i] == 2;
  }
}
