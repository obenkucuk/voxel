import 'dart:io';

enum EngineTarget {
  ours(
    cliName: 'ours',
    label: 'Ours (12B Instanced)',
    bundleSuffix: 'ours',
    appName: 'VoxelMinecraft_Ours.app',
    enginePath: '../../../../packages/voxel_engine',
    scenePath: '../../../../packages/voxel_scene',
  ),
  stock(
    cliName: 'stock',
    label: 'Stock (fluttely)',
    bundleSuffix: 'stock',
    appName: 'VoxelMinecraft_Stock.app',
    enginePath: '../../packages/voxel_engine',
    scenePath: '../../packages/voxel_scene',
  );

  const EngineTarget({
    required this.cliName,
    required this.label,
    required this.bundleSuffix,
    required this.appName,
    required this.enginePath,
    required this.scenePath,
  });

  final String cliName;
  final String label;
  final String bundleSuffix;
  final String appName;
  final String enginePath;
  final String scenePath;

  static EngineTarget parse(String raw) => switch (raw.trim().toLowerCase()) {
        'ours' => EngineTarget.ours,
        'stock' => EngineTarget.stock,
        _ => throw ArgumentError.value(raw, 'engine', 'Expected "ours" or "stock"'),
      };
}

const _baseBundleId = 'com.example.voxelGameMinecraft';
const _fvmBinDir = '/Users/obenkucuk/fvm/versions/3.50.0/bin';

String get _repoRoot {
  final scriptDir = File.fromUri(Platform.script).parent.parent;
  return scriptDir.path;
}

String get _appDir => '$_repoRoot/reference/voxel_game/examples/voxel_game_minecraft';
String get _pubspecPath => '$_appDir/pubspec.yaml';
String get _appInfoPath => '$_appDir/macos/Runner/Configs/AppInfo.xcconfig';
String get _buildOutDir => '$_repoRoot/build';

Map<String, String> _childEnv() {
  final env = Map<String, String>.of(Platform.environment);
  final existingPath = env['PATH'] ?? '';
  final dartBin = File(Platform.resolvedExecutable).parent.path;
  env['PATH'] = '$_fvmBinDir:$dartBin:$existingPath';
  return env;
}

/// Rewrites `voxel_engine` and `voxel_scene` paths inside `dependency_overrides`
/// in `examples/voxel_game_minecraft/pubspec.yaml` while preserving formatting.
void _writeEngineOverrides(EngineTarget target) {
  final file = File(_pubspecPath);
  var text = file.readAsStringSync();

  final enginePattern = RegExp(
    r'(dependency_overrides:[\s\S]*?^\s{2}voxel_engine:\s*\n\s{4}path:\s*)([^\n]+)',
    multiLine: true,
  );
  final scenePattern = RegExp(
    r'(dependency_overrides:[\s\S]*?^\s{2}voxel_scene:\s*\n\s{4}path:\s*)([^\n]+)',
    multiLine: true,
  );

  if (!enginePattern.hasMatch(text) || !scenePattern.hasMatch(text)) {
    throw StateError('Could not locate voxel_engine/voxel_scene dependency_overrides in $_pubspecPath');
  }

  text = text.replaceFirstMapped(enginePattern, (m) => '${m.group(1)}${target.enginePath}');
  text = text.replaceFirstMapped(scenePattern, (m) => '${m.group(1)}${target.scenePath}');
  file.writeAsStringSync(text);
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

Future<void> _switchTo(EngineTarget target) async {
  stdout.writeln('[play_minecraft] Switching voxel_game_minecraft -> ${target.cliName} (${target.label})');
  _writeEngineOverrides(target);
  await _runChecked('flutter', ['pub', 'get'], workingDirectory: _appDir);
}

Future<void> _runApp(EngineTarget target, String modeFlag) async {
  await _switchTo(target);
  await _runChecked(
    'flutter',
    [
      'run',
      '-d',
      'macos',
      modeFlag,
      '--dart-define=VOXEL_ENGINE_LABEL=${target.label}',
    ],
    workingDirectory: _appDir,
  );
}

Future<void> _buildBundle(EngineTarget target, String originalAppInfo) async {
  await _switchTo(target);

  final bundleId = '$_baseBundleId.${target.bundleSuffix}';
  final appInfoFile = File(_appInfoPath);
  final updatedAppInfo = originalAppInfo.replaceFirst(
    RegExp(r'^PRODUCT_BUNDLE_IDENTIFIER\s*=.*$', multiLine: true),
    'PRODUCT_BUNDLE_IDENTIFIER = $bundleId',
  );
  if (updatedAppInfo == originalAppInfo) {
    throw StateError('Could not update PRODUCT_BUNDLE_IDENTIFIER in $_appInfoPath');
  }
  appInfoFile.writeAsStringSync(updatedAppInfo);

  await _runChecked(
    'flutter',
    [
      'build',
      'macos',
      '--release',
      '--dart-define=VOXEL_ENGINE_LABEL=${target.label}',
    ],
    workingDirectory: _appDir,
  );

  final builtApp = Directory('$_appDir/build/macos/Build/Products/Release/voxel_game_minecraft.app');
  if (!builtApp.existsSync()) {
    throw StateError('Expected release bundle not found at ${builtApp.path}');
  }

  Directory(_buildOutDir).createSync(recursive: true);
  final destApp = Directory('$_buildOutDir/${target.appName}');
  if (destApp.existsSync()) {
    destApp.deleteSync(recursive: true);
  }

  await _runChecked(
    'ditto',
    [builtApp.path, destApp.path],
    workingDirectory: _repoRoot,
  );
  stdout.writeln('[play_minecraft] Built ${destApp.path} ($bundleId)');
}

Future<void> _buildBoth() async {
  final appInfoFile = File(_appInfoPath);
  final originalAppInfo = appInfoFile.readAsStringSync();

  try {
    await _buildBundle(EngineTarget.stock, originalAppInfo);
    await _buildBundle(EngineTarget.ours, originalAppInfo);
  } finally {
    appInfoFile.writeAsStringSync(originalAppInfo);
    await _switchTo(EngineTarget.ours);
  }

  stdout.writeln('');
  stdout.writeln('Both macOS Release apps are ready:');
  stdout.writeln('  open $_buildOutDir/${EngineTarget.ours.appName}');
  stdout.writeln('  open $_buildOutDir/${EngineTarget.stock.appName}');
}

String _parseModeFlag(List<String> rest) {
  var modeFlag = '--release';
  for (final arg in rest) {
    switch (arg) {
      case '--debug':
      case '--profile':
      case '--release':
        modeFlag = arg;
      default:
        throw ArgumentError.value(arg, 'flag', 'Expected --debug, --profile, or --release');
    }
  }
  return modeFlag;
}

void _printUsage() {
  stdout.writeln('''
Usage:
  fvm dart run tool/play_minecraft.dart ours [--debug|--profile|--release]
  fvm dart run tool/play_minecraft.dart stock [--debug|--profile|--release]
  fvm dart run tool/play_minecraft.dart switch <ours|stock>
  fvm dart run tool/play_minecraft.dart build-both
''');
}

Future<void> main(List<String> args) async {
  if (args.isEmpty || args.first == '-h' || args.first == '--help') {
    _printUsage();
    exit(args.isEmpty ? 64 : 0);
  }

  final cmd = args.first;
  switch (cmd) {
    case 'ours':
    case 'stock':
      final target = EngineTarget.parse(cmd);
      final modeFlag = _parseModeFlag(args.sublist(1));
      await _runApp(target, modeFlag);
    case 'switch':
      if (args.length != 2) {
        _printUsage();
        exit(64);
      }
      await _switchTo(EngineTarget.parse(args[1]));
    case 'build-both':
      if (args.length != 1) {
        _printUsage();
        exit(64);
      }
      await _buildBoth();
    default:
      stderr.writeln('Unknown command: $cmd');
      _printUsage();
      exit(64);
  }
}
