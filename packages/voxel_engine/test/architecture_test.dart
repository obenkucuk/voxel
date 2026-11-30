import 'dart:io';

import 'package:test/test.dart';

void main() {
  const allowedSubjectDeps = <String, Set<String>>{
    'core': <String>{},
    'shape': {'core'},
    'codec': {'core'},
    'spatial': {'core', 'shape'},
    'meshing': {'core', 'shape'},
    'streaming': {'core', 'codec', 'meshing'},
    'worker': {'core', 'codec', 'spatial', 'meshing'},
    'worldgen': {'core', 'codec', 'shape', 'streaming'},
  };

  final importRe = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);
  final exportStatementRe = RegExp(r'''^\s*export\s+['"][^'"]+['"][^;]*;''', multiLine: true);

  test('voxel_engine lib/ contains zero Flutter, dart:ui, or flutter_scene imports', () {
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
      }
    }
  });

  test('src subjects obey strict acyclic import DAG', () {
    final srcDir = Directory('lib/src');
    final subjects = srcDir.listSync().whereType<Directory>().map((d) => d.path.split('/').last).toSet();
    expect(subjects, allowedSubjectDeps.keys.toSet());

    final srcRoot = srcDir.absolute.uri;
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
            final srcPrefix = srcRoot.toString();
            if (resolved.startsWith(srcPrefix)) {
              final rel = resolved.substring(srcPrefix.length);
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
          final pkgSubject = RegExp(r'^package:voxel_engine/(?:src/)?([a-z_]+)[./]').firstMatch(uri);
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

  test('lib/*.dart barrels stay clean and lib/src/** has no unintended exports', () {
    final coreExports = exportStatementRe
        .allMatches(File('lib/core.dart').readAsStringSync())
        .map((m) => m.group(0)!)
        .toList();
    for (final forbidden in const ['spatial', 'streaming', 'codec', 'meshing', 'net', 'simulation']) {
      for (final stmt in coreExports) {
        expect(stmt.contains(forbidden), isFalse, reason: 'lib/core.dart must not export $forbidden: $stmt');
      }
    }

    final workerExports = exportStatementRe
        .allMatches(File('lib/worker.dart').readAsStringSync())
        .map((m) => m.group(0)!)
        .toList();
    for (final forbidden in const [
      'voxel_worker_buffers',
      'voxel_worker_protocol',
      'voxel_worker_service',
      'voxel_worker_entry',
    ]) {
      for (final stmt in workerExports) {
        expect(stmt.contains(forbidden), isFalse, reason: 'lib/worker.dart must not export $forbidden: $stmt');
      }
    }

    for (final file in Directory(
      'lib/src',
    ).listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      final content = file.readAsStringSync();
      for (final match in exportStatementRe.allMatches(content)) {
        final stmt = match.group(0)!;
        expect(
          stmt.contains(' if ('),
          isTrue,
          reason: '${file.path} contains non-conditional export inside lib/src/: $stmt',
        );
      }
    }
  });

  test('tests use public barrels except white-box unit tests', () {
    const allowedWhiteBoxTests = <String>{'terrain_mesher_components_test.dart', 'voxel_worker_pool_test.dart'};
    final testDir = Directory('test');
    for (final file in testDir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      final name = file.uri.pathSegments.last;
      if (allowedWhiteBoxTests.contains(name)) continue;
      final content = file.readAsStringSync();
      for (final match in importRe.allMatches(content)) {
        final uri = match.group(1)!;
        expect(
          uri.startsWith('package:voxel_engine/src/'),
          isFalse,
          reason: '${file.path} imports internal src URI $uri instead of public barrels',
        );
      }
    }
  });
}
