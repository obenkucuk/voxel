import 'dart:io';

const _fvmBinDir = '/Users/obenkucuk/fvm/versions/3.50.0/bin';

const _oursPubspec = '''
# The kit's pub workspace. It is not a package: the four packages and their examples live
# under packages/, and one `flutter pub get` here resolves them all.
name: voxel_game_workspace
publish_to: none

environment:
  sdk: ^3.14.0

workspace:
  - packages/sound_recipes
  - packages/voxel_game
  - packages/voxel_game/example

dependency_overrides:
  voxel_engine:
    path: ../../packages/voxel_engine
  voxel_scene:
    path: ../../packages/voxel_scene
''';

const _stockPubspec = '''
# The kit's pub workspace. It is not a package: the four packages and their examples live
# under packages/, and one `flutter pub get` here resolves them all.
name: voxel_game_workspace
publish_to: none

environment:
  sdk: ^3.13.0

workspace:
  - packages/sound_recipes
  - packages/voxel_engine
  - packages/voxel_game
  - packages/voxel_game/example
  - packages/voxel_scene
  - packages/voxel_scene/example
''';

String get _repoRoot => File.fromUri(Platform.script).parent.parent.path;
String get _refRoot => '$_repoRoot/reference/voxel_game';
String get _refPubspec => '$_refRoot/pubspec.yaml';
String get _perfDir => '$_repoRoot/docs/perf';
String get _oursOut => '$_perfDir/live_ours.jsonl';
String get _stockOut => '$_perfDir/live_stock.jsonl';

Map<String, String> _childEnv() {
  final env = Map<String, String>.of(Platform.environment);
  final existingPath = env['PATH'] ?? '';
  final dartBin = File(Platform.resolvedExecutable).parent.path;
  env['PATH'] = '$_fvmBinDir:$dartBin:$existingPath';
  return env;
}

Future<void> _runChecked(
  String executable,
  List<String> args, {
  required String workingDirectory,
}) async {
  stdout.writeln('> $executable ${args.join(' ')}');
  final proc = await Process.start(
    executable,
    args,
    workingDirectory: workingDirectory,
    environment: _childEnv(),
    mode: ProcessStartMode.inheritStdio,
  );
  final code = await proc.exitCode;
  if (code != 0) {
    throw ProcessException(executable, args, 'Exited with code $code', code);
  }
}

void _deleteIfExists(String path) {
  final file = File(path);
  if (file.existsSync()) {
    file.deleteSync();
  }
}

Future<void> _killStaleExamples() async {
  await Process.run('pkill', ['-f', 'voxel_game_example']);
}

List<String> _buildBenchmarkArgs(String outFile, List<String> userArgs) {
  final hasRuns = userArgs.contains('--runs');
  final hasRepeat = userArgs.contains('--repeat');
  final hasSeconds = userArgs.contains('--seconds');
  final hasCooldown = userArgs.contains('--cooldown');
  return [
    'tool/run_benchmark.dart',
    if (!hasRuns) ...['--runs', 'orbit:6,orbit:12,fly:6,fly:12,mobs:6'],
    if (!hasRepeat) ...['--repeat', '1'],
    if (!hasSeconds) ...['--seconds', '8'],
    if (!hasCooldown) ...['--cooldown', '2'],
    '--out',
    outFile,
    ...userArgs,
  ];
}

Future<void> _runSide({
  required String label,
  required String pubspecContent,
  required String outFile,
  required List<String> userArgs,
}) async {
  stdout.writeln('');
  stdout.writeln('=== Benchmark: $label ===');
  File(_refPubspec).writeAsStringSync(pubspecContent);
  await _runChecked('flutter', ['pub', 'get'], workingDirectory: _refRoot);
  await _runChecked(
    'dart',
    _buildBenchmarkArgs(outFile, userArgs),
    workingDirectory: _refRoot,
  );
}

Future<void> main(List<String> args) async {
  await _killStaleExamples();

  Directory(_perfDir).createSync(recursive: true);
  _deleteIfExists(_oursOut);
  _deleteIfExists(_stockOut);

  final pubspecFile = File(_refPubspec);
  final originalPubspec = pubspecFile.readAsStringSync();

  try {
    await _runSide(
      label: 'Ours (12B Instanced + Greedy + VoxelPrefab)',
      pubspecContent: _oursPubspec,
      outFile: _oursOut,
      userArgs: args,
    );
    await _runSide(
      label: 'Stock (fluttely baseline)',
      pubspecContent: _stockPubspec,
      outFile: _stockOut,
      userArgs: args,
    );
  } finally {
    pubspecFile.writeAsStringSync(originalPubspec);
    await _runChecked('flutter', ['pub', 'get'], workingDirectory: _refRoot);
  }

  stdout.writeln('');
  stdout.writeln('=== Stock Summary ===');
  await _runChecked(
    'dart',
    ['tool/run_benchmark.dart', '--summarize', _stockOut],
    workingDirectory: _refRoot,
  );

  stdout.writeln('');
  stdout.writeln('=== Ours Summary ===');
  await _runChecked(
    'dart',
    ['tool/run_benchmark.dart', '--summarize', _oursOut],
    workingDirectory: _refRoot,
  );

  stdout.writeln('');
  stdout.writeln('=== A/B Comparison (Stock -> Ours) ===');
  await _runChecked(
    'dart',
    ['tool/run_benchmark.dart', '--compare', _stockOut, _oursOut],
    workingDirectory: _refRoot,
  );
}
