// Compiles terrain.shaderbundle and voxel.shaderbundle into assets/shaders/.
//
//   cd packages/voxel_scene && fvm dart tool/build_shaders.dart
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

Future<void> main() async {
  final flutter = Process.runSync('which', ['flutter']).stdout.toString().trim();
  if (flutter.isEmpty) {
    stderr.writeln('flutter is not on PATH');
    exit(1);
  }
  final flutterRoot = File(File(flutter).resolveSymbolicLinksSync()).parent.parent.path;
  final engine = '$flutterRoot/bin/cache/artifacts/engine/darwin-x64';
  final impellerc = '$engine/impellerc';
  if (!File(impellerc).existsSync()) {
    stderr.writeln('impellerc not found at $impellerc');
    exit(1);
  }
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
    'VoxelRounded': {'type': 'vertex', 'file': 'shaders/voxel_rounded.vert'},
  });
}
