// Copyright 2026 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:io';

import 'package:devtools_shared/src/utils/io_file_utils.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('isValidLocalAbsolutePath', () {
    test('accepts valid local absolute paths', () {
      final validPath = Directory.systemTemp.path;
      expect(isValidLocalAbsolutePath(validPath), isTrue);
      expect(
        isValidLocalAbsolutePath(p.join(validPath, 'sub', 'file.json')),
        isTrue,
      );
    });

    test('rejects empty, null-byte, relative, and UNC/device paths', () {
      for (final invalidPath in <String>[
        '',
        '/tmp/app\x00',
        'relative/path',
        '.',
        '../app',
        r'\\server\share\app',
        '//server/share/app',
        r'\\?\C:\app',
        r'\/server/share',
        r'/\server/share',
      ]) {
        expect(
          isValidLocalAbsolutePath(invalidPath),
          isFalse,
          reason: invalidPath,
        );
      }
    });

    test('rejects Windows drive-relative and root-relative paths', () {
      for (final invalidPath in <String>[r'C:relative', r'\root_relative']) {
        expect(
          isValidLocalAbsolutePath(invalidPath),
          isFalse,
          reason: invalidPath,
        );
      }
    }, testOn: 'windows');
  });

  group('validateLocalPackageDirectory', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('io_file_utils_test_');
    });

    tearDown(() {
      tmpDir.deleteSync(recursive: true);
    });

    test('accepts directory with pubspec.yaml and resolves symlinks', () {
      final realProject = Directory(p.join(tmpDir.path, 'real_app'))
        ..createSync();
      File(
        p.join(realProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: real_app\n');
      final symlinkProject = Link(p.join(tmpDir.path, 'link_app'))
        ..createSync(realProject.path);

      final result = validateLocalPackageDirectory(
        symlinkProject.path,
        environment: const <String, String>{},
      );
      expect(result.error, isNull);
      expect(
        result.resolvedPath,
        p.normalize(realProject.resolveSymbolicLinksSync()),
      );
    });

    test(
      'accepts .dart_tool/package_config.json only when allowPackageConfigOnly is true',
      () {
        final configOnlyDir = Directory(p.join(tmpDir.path, 'config_only'))
          ..createSync();
        File(
          p.join(configOnlyDir.path, '.dart_tool', 'package_config.json'),
        ).createSync(recursive: true);

        final strictResult = validateLocalPackageDirectory(
          configOnlyDir.path,
          environment: const <String, String>{},
        );
        expect(strictResult.resolvedPath, isNull);
        expect(strictResult.error, contains('pubspec.yaml'));

        final relaxedResult = validateLocalPackageDirectory(
          configOnlyDir.path,
          allowPackageConfigOnly: true,
          environment: const <String, String>{},
        );
        expect(relaxedResult.error, isNull);
        expect(
          relaxedResult.resolvedPath,
          p.normalize(configOnlyDir.resolveSymbolicLinksSync()),
        );
      },
    );

    test('rejects empty, null-byte, relative, and UNC/device paths', () {
      for (final invalidPath in <String>[
        '',
        '/tmp/app\x00',
        'relative/path',
        '.',
        '../app',
        r'\\server\share\app',
        '//server/share/app',
        r'\\?\C:\app',
        r'\/server/share',
      ]) {
        final result = validateLocalPackageDirectory(
          invalidPath,
          environment: const <String, String>{},
        );
        expect(result.resolvedPath, isNull, reason: invalidPath);
        expect(result.error, isNotNull, reason: invalidPath);
      }
    });

    test('rejects non-existent path, regular file, and broken symlink', () {
      final nonExistent = p.join(tmpDir.path, 'does_not_exist');
      expect(
        validateLocalPackageDirectory(
          nonExistent,
          environment: const <String, String>{},
        ).error,
        contains('directory does not exist'),
      );

      final regularFile = File(p.join(tmpDir.path, 'file.txt'))
        ..writeAsStringSync('hello');
      expect(
        validateLocalPackageDirectory(
          regularFile.path,
          environment: const <String, String>{},
        ).error,
        contains('directory does not exist'),
      );

      final brokenLink = Link(p.join(tmpDir.path, 'broken_link'))
        ..createSync(nonExistent);
      expect(
        validateLocalPackageDirectory(
          brokenLink.path,
          environment: const <String, String>{},
        ).error,
        isNotNull,
      );
    });

    test('rejects directory without package markers', () {
      final emptyDir = Directory(p.join(tmpDir.path, 'no_markers'))
        ..createSync();
      Directory(p.join(emptyDir.path, '.dart_tool')).createSync();

      final strictResult = validateLocalPackageDirectory(
        emptyDir.path,
        environment: const <String, String>{},
      );
      expect(strictResult.resolvedPath, isNull);
      expect(strictResult.error, contains('pubspec.yaml'));

      final relaxedResult = validateLocalPackageDirectory(
        emptyDir.path,
        allowPackageConfigOnly: true,
        environment: const <String, String>{},
      );
      expect(relaxedResult.resolvedPath, isNull);
      expect(
        relaxedResult.error,
        contains('pubspec.yaml or .dart_tool/package_config.json'),
      );
    });

    test('rejects filesystem root and symlink to filesystem root', () {
      final fsRoot = p.rootPrefix(tmpDir.path);
      final rootResult = validateLocalPackageDirectory(
        fsRoot,
        environment: const <String, String>{},
      );
      expect(rootResult.resolvedPath, isNull);
      expect(rootResult.error, contains('filesystem root'));

      final symlinkToRoot = Link(p.join(tmpDir.path, 'root_link'))
        ..createSync(fsRoot);
      final symlinkResult = validateLocalPackageDirectory(
        symlinkToRoot.path,
        environment: const <String, String>{},
      );
      expect(symlinkResult.resolvedPath, isNull);
      expect(symlinkResult.error, contains('filesystem root'));
    });

    test('rejects user home directory, its ancestors, and symlinks to home '
        '(HOME and case-insensitive USERPROFILE)', () {
      final fakeParent = Directory(p.join(tmpDir.path, 'users'))..createSync();
      final fakeHome = Directory(p.join(fakeParent.path, 'alice'))
        ..createSync();
      File(
        p.join(fakeParent.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: parent\n');
      File(
        p.join(fakeHome.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: home\n');
      final symlinkToHome = Link(p.join(tmpDir.path, 'home_link'))
        ..createSync(fakeHome.path);
      final projectUnderHome = Directory(p.join(fakeHome.path, 'my_app'))
        ..createSync();
      File(
        p.join(projectUnderHome.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: my_app\n');

      final env = <String, String>{'HOME': fakeHome.path};

      expect(
        validateLocalPackageDirectory(fakeHome.path, environment: env).error,
        contains('user home directory'),
      );
      expect(
        validateLocalPackageDirectory(fakeParent.path, environment: env).error,
        contains('user home directory'),
      );
      expect(
        validateLocalPackageDirectory(
          symlinkToHome.path,
          environment: env,
        ).error,
        contains('user home directory'),
      );
      expect(
        validateLocalPackageDirectory(
          fakeHome.path,
          environment: <String, String>{'USERPROFILE': fakeHome.path},
        ).error,
        contains('user home directory'),
      );
      expect(
        validateLocalPackageDirectory(
          fakeHome.path,
          environment: <String, String>{'UserProfile': fakeHome.path},
        ).error,
        contains('user home directory'),
      );

      // Projects nested inside the user's home directory are allowed.
      final nestedResult = validateLocalPackageDirectory(
        projectUnderHome.path,
        environment: env,
      );
      expect(nestedResult.error, isNull);
      expect(
        nestedResult.resolvedPath,
        p.normalize(projectUnderHome.resolveSymbolicLinksSync()),
      );
    });
  });
}
