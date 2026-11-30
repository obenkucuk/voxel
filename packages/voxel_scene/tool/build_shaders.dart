// Compiles terrain.shaderbundle and voxel.shaderbundle into assets/shaders/.
//
//   cd packages/voxel_scene && fvm dart tool/build_shaders.dart
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

String? _findFlutterRoot() {
  String firstLine(ProcessResult result) {
    if (result.exitCode != 0) return '';
    for (final line in result.stdout.toString().split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isNotEmpty) return trimmed;
    }
    return '';
  }

  final locator = Platform.isWindows ? 'where' : 'which';
  var flutter = firstLine(Process.runSync(locator, ['flutter']));
  if (flutter.isEmpty) {
    flutter = firstLine(Process.runSync('fvm', ['exec', locator, 'flutter']));
  }
  if (flutter.isNotEmpty) {
    return File(File(flutter).resolveSymbolicLinksSync()).parent.parent.path;
  }
  final envRoot = Platform.environment['FLUTTER_ROOT'];
  if (envRoot != null && Directory(envRoot).existsSync()) {
    return envRoot;
  }
  // When invoked via `<flutter>/bin/cache/dart-sdk/bin/dart`.
  final dartDir = File(Platform.resolvedExecutable).resolveSymbolicLinksSync();
  final candidate = Directory(dartDir).parent.parent.parent.parent.parent.path;
  if (Directory('$candidate/bin/cache/artifacts/engine').existsSync()) {
    return candidate;
  }
  return null;
}

({String engine, String impellerc})? _findImpellerc(String flutterRoot) {
  final List<String> archDirs;
  final String exeName;
  if (Platform.isMacOS) {
    archDirs = const ['darwin-arm64', 'darwin-x64'];
    exeName = 'impellerc';
  } else if (Platform.isLinux) {
    archDirs = const ['linux-x64', 'linux-arm64'];
    exeName = 'impellerc';
  } else if (Platform.isWindows) {
    archDirs = const ['windows-x64', 'windows-arm64'];
    exeName = 'impellerc.exe';
  } else {
    return null;
  }

  final sep = Platform.pathSeparator;
  for (final arch in archDirs) {
    final engine = '$flutterRoot${sep}bin${sep}cache${sep}artifacts${sep}engine$sep$arch';
    final impellerc = '$engine$sep$exeName';
    if (File(impellerc).existsSync()) {
      return (engine: engine, impellerc: impellerc);
    }
  }
  return null;
}

Future<void> main() async {
  final flutterRoot = _findFlutterRoot();
  if (flutterRoot == null) {
    stderr.writeln('flutter SDK could not be located on PATH or via fvm');
    exit(1);
  }
  final found = _findImpellerc(flutterRoot);
  if (found == null) {
    stderr.writeln('impellerc not found under $flutterRoot/bin/cache/artifacts/engine');
    exit(1);
  }
  final (:engine, :impellerc) = found;
  final sceneLib = await Isolate.resolvePackageUri(Uri.parse('package:flutter_scene/scene.dart'));
  if (sceneLib == null) {
    stderr.writeln('flutter_scene is not resolvable; run flutter pub get first');
    exit(1);
  }
  final sceneShaders = sceneLib.resolve('../shaders/').toFilePath();
  Directory('assets/shaders').createSync(recursive: true);

  void buildBundle(String outputPath, Map<String, Map<String, String>> manifestMap) {
    final manifest = jsonEncode(manifestMap);
    final args = [
      '--sl=$outputPath',
      '--shader-bundle=$manifest',
      '--gles-language-version=300',
      '--include=shaders',
      '--include=$engine/shader_lib',
      '--include=$sceneShaders',
    ];
    stdout.writeln('$impellerc ${args.join(' ')}');
    final r = Process.runSync(impellerc, args);
    stdout.write(r.stdout);
    stderr.write(r.stderr);
    if (r.exitCode != 0) exit(r.exitCode);
    stdout.writeln('wrote $outputPath (${File(outputPath).lengthSync()} bytes)');
  }

  buildBundle('assets/shaders/terrain.shaderbundle', {
    'TerrainFragment': {'type': 'fragment', 'file': 'shaders/terrain.frag'},
    'TerrainCubeFragment': {'type': 'fragment', 'file': 'shaders/terrain_cube.frag'},
    'TerrainVertex': {'type': 'vertex', 'file': 'shaders/terrain_instanced.vert'},
    'TerrainDepthVertex': {'type': 'vertex', 'file': 'shaders/terrain_instanced_depth.vert'},
  });

  buildBundle('assets/shaders/voxel.shaderbundle', {
    'VoxelFaces': {'type': 'vertex', 'file': 'shaders/voxel_faces.vert'},
    'VoxelFacesDepth': {'type': 'vertex', 'file': 'shaders/voxel_faces_depth.vert'},
    'VoxelRounded': {'type': 'vertex', 'file': 'shaders/voxel_rounded.vert'},
    'VoxelRoundedDepth': {'type': 'vertex', 'file': 'shaders/voxel_rounded_depth.vert'},
  });
}
