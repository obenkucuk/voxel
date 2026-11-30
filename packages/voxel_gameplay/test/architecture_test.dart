import 'dart:io';

import 'package:test/test.dart';

void main() {
  final importRe = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);

  const allowedSubjectDeps = <String, Set<String>>{
    'simulation': <String>{},
    'content': {'simulation'},
    'signals': {'simulation'},
    'structures': <String>{},
    'net': <String>{},
  };

  test('voxel_gameplay lib/ contains zero Flutter, dart:ui, flutter_scene, or voxel_engine/src imports', () {
    final libDir = Directory('lib');
    expect(libDir.existsSync(), isTrue);
    final dartFiles = libDir
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))
        .toList();
    expect(dartFiles, isNotEmpty);

    for (final file in dartFiles) {
      final content = file.readAsStringSync();
      for (final match in importRe.allMatches(content)) {
        final uri = match.group(1)!;
        expect(uri.startsWith('package:flutter/'), isFalse, reason: '${file.path} imports $uri');
        expect(uri.startsWith('package:flutter_test/'), isFalse, reason: '${file.path} imports $uri');
        expect(uri.startsWith('package:flutter_scene'), isFalse, reason: '${file.path} imports $uri');
        expect(uri == 'dart:ui', isFalse, reason: '${file.path} imports dart:ui');
        expect(uri.startsWith('package:voxel_engine/src/'), isFalse, reason: '${file.path} imports $uri');
      }
    }
  });

  test('src subjects obey strict acyclic import DAG', () {
    final srcDir = Directory('lib/src');
    final subjects = srcDir.listSync().whereType<Directory>().map((d) => d.path.split('/').last).toSet();
    expect(subjects, allowedSubjectDeps.keys.toSet());

    final srcRoot = srcDir.absolute.uri.toString();
    for (final subject in subjects) {
      final allowed = allowedSubjectDeps[subject]!;
      final subjectDir = Directory('lib/src/$subject');
      for (final file
          in subjectDir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
        final content = file.readAsStringSync();
        for (final match in importRe.allMatches(content)) {
          final uri = match.group(1)!;
          if (uri.startsWith('.')) {
            final resolved = file.absolute.uri.resolve(uri).toString();
            if (resolved.startsWith(srcRoot)) {
              final rel = resolved.substring(srcRoot.length);
              final slash = rel.indexOf('/');
              final target = slash == -1 ? rel : rel.substring(0, slash);
              if (target != subject && allowedSubjectDeps.containsKey(target)) {
                expect(
                  allowed.contains(target),
                  isTrue,
                  reason: '${file.path} imports forbidden subject "$target" via $uri (allowed: $allowed)',
                );
              }
            }
          }
          final pkgSubject = RegExp(r'^package:voxel_gameplay/(?:src/)?([a-z_]+)[./]').firstMatch(uri);
          if (pkgSubject != null) {
            final target = pkgSubject.group(1)!;
            if (target != subject && allowedSubjectDeps.containsKey(target)) {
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
