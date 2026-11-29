import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final importRe = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);

  const allowedDeps = <String, Set<String>>{
    'scene': <String>{},
    'board': {'scene'},
    'terrain': {'scene'},
  };

  test('voxel_scene lib/src folders obey acyclic board/terrain/scene boundaries', () {
    final srcDir = Directory('lib/src');
    expect(srcDir.existsSync(), isTrue);
    final subjects = srcDir.listSync().whereType<Directory>().map((d) => d.path.split('/').last).toSet();
    expect(subjects, allowedDeps.keys.toSet());

    final srcRoot = srcDir.absolute.uri.toString();
    for (final subject in subjects) {
      final allowed = allowedDeps[subject]!;
      final dir = Directory('lib/src/$subject');
      for (final file in dir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
        final content = file.readAsStringSync();
        for (final match in importRe.allMatches(content)) {
          final uri = match.group(1)!;
          if (uri.startsWith('.')) {
            final resolved = file.absolute.uri.resolve(uri).toString();
            if (resolved.startsWith(srcRoot)) {
              final rel = resolved.substring(srcRoot.length);
              final slash = rel.indexOf('/');
              final target = slash == -1 ? rel : rel.substring(0, slash);
              if (target != subject && allowedDeps.containsKey(target)) {
                expect(
                  allowed.contains(target),
                  isTrue,
                  reason: '${file.path} imports forbidden subject "$target" via $uri (allowed: $allowed)',
                );
              }
            }
          }
          final pkg = RegExp(r'^package:voxel_scene/(?:src/)?([a-z_]+)[./]').firstMatch(uri);
          if (pkg != null) {
            final target = pkg.group(1)!;
            if (target != subject && allowedDeps.containsKey(target)) {
              expect(
                allowed.contains(target),
                isTrue,
                reason: '${file.path} package-imports forbidden subject "$target"',
              );
            }
          }
        }
      }
    }
  });
}
