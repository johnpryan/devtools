// Copyright 2026 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:convert';

import 'package:devtools_shared/src/server/file_system.dart' hide fileSystem;
import 'package:file/memory.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

void main() {
  group('LocalFileSystem.devToolsFileFromPath', () {
    late MemoryFileSystem fs;

    setUp(() {
      fs = MemoryFileSystem();
      fs
          .directory(FileSystemExtension.devToolsDir)
          .parent
          .createSync(recursive: true);
    });

    group('path validation', () {
      // These inputs must be rejected before any filesystem access so that reads
      // stay confined to the ~/.flutter-devtools/ directory.

      test('rejects absolute paths', () {
        final root = path.style == .windows ? 'C:\\' : '/';
        // `path.join()` discards the base directory when its second argument is
        // absolute, so an absolute path would otherwise escape the DevTools
        // directory and read an arbitrary file on disk.
        expect(
          fs.devToolsFileFromPath(path.join('${root}etc', 'passwd')),
          isNull,
        );
        expect(
          fs.devToolsFileFromPath(
            path.join('${root}absolute', 'path', 'to', 'file.json'),
          ),
          isNull,
        );
      });

      test('rejects paths containing ".."', () {
        expect(fs.devToolsFileFromPath('..'), isNull);
        expect(
          fs.devToolsFileFromPath(path.join('..', '..', '..', 'etc', 'passwd')),
          isNull,
        );
        expect(
          fs.devToolsFileFromPath(
            path.join('subdir', '..', '..', 'escape.json'),
          ),
          isNull,
        );
      });

      test('rejects paths containing null bytes or cross-platform absolute '
          'paths', () {
        expect(fs.devToolsFileFromPath('file\x00.json'), isNull);
        expect(fs.devToolsFileFromPath('/etc/passwd'), isNull);
        expect(fs.devToolsFileFromPath(r'C:\Windows\win.ini'), isNull);
      });
    });

    group('symlink containment', () {
      test('rejects file symlink pointing outside DevTools directory', () {
        final outsideFile = fs.file(
          path.join(
            fs.directory(FileSystemExtension.devToolsDir).parent.path,
            'secret.json',
          ),
        )..writeAsStringSync('{"secret": true}');

        fs
            .directory(FileSystemExtension.devToolsDir)
            .createSync(recursive: true);
        fs
            .link(path.join(FileSystemExtension.devToolsDir, 'escape.json'))
            .createSync(outsideFile.path);

        expect(fs.devToolsFileFromPath('escape.json'), isNull);
        expect(fs.devToolsFileAsJson('escape.json'), isNull);
      });

      test('rejects directory symlink pointing outside DevTools directory', () {
        final outsideDir = fs.directory(
          path.join(
            fs.directory(FileSystemExtension.devToolsDir).parent.path,
            'outside_dir',
          ),
        )..createSync(recursive: true);
        fs
            .file(path.join(outsideDir.path, 'secret.json'))
            .writeAsStringSync('{"secret": true}');

        fs
            .directory(FileSystemExtension.devToolsDir)
            .createSync(recursive: true);
        fs
            .link(path.join(FileSystemExtension.devToolsDir, 'linked_dir'))
            .createSync(outsideDir.path);

        expect(
          fs.devToolsFileFromPath(path.join('linked_dir', 'secret.json')),
          isNull,
        );
        expect(
          fs.devToolsFileAsJson(path.join('linked_dir', 'secret.json')),
          isNull,
        );
      });

      test('rejects broken and circular symlinks', () {
        fs
            .directory(FileSystemExtension.devToolsDir)
            .createSync(recursive: true);
        fs
            .link(path.join(FileSystemExtension.devToolsDir, 'broken.json'))
            .createSync(
              path.join(FileSystemExtension.devToolsDir, 'missing.json'),
            );
        expect(fs.devToolsFileFromPath('broken.json'), isNull);

        final loopA = path.join(FileSystemExtension.devToolsDir, 'loop_a.json');
        final loopB = path.join(FileSystemExtension.devToolsDir, 'loop_b.json');
        fs.link(loopA).createSync(loopB);
        fs.link(loopB).createSync(loopA);
        expect(fs.devToolsFileFromPath('loop_a.json'), isNull);
      });

      test('allows symlink pointing within DevTools directory', () {
        final realFile =
            fs.file(
                path.join(FileSystemExtension.devToolsDir, 'sub', 'real.json'),
              )
              ..createSync(recursive: true)
              ..writeAsStringSync('{"ok": true}');

        fs
            .link(path.join(FileSystemExtension.devToolsDir, 'alias.json'))
            .createSync(realFile.path);

        final resolved = fs.devToolsFileFromPath('alias.json');
        expect(resolved, isNotNull);
        expect(resolved!.path, realFile.path);
      });
    });

    test('returns file when path is valid and file exists', () {
      final testFile = fs.file(
        path.join(FileSystemExtension.devToolsDir, 'sub', 'file.json'),
      )..createSync(recursive: true);

      final file = fs.devToolsFileFromPath(path.join('sub', 'file.json'))!;
      expect(file.path, testFile.path);
    });

    test('returns null when path is valid but file does not exist', () {
      final file = fs.devToolsFileFromPath(
        path.join('sub', 'non_existent.json'),
      );
      expect(file, isNull);
    });
  });

  group('LocalFileSystem.devToolsFileAsJson', () {
    late MemoryFileSystem fs;

    setUp(() {
      fs = MemoryFileSystem();
      fs
          .directory(FileSystemExtension.devToolsDir)
          .parent
          .createSync(recursive: true);
    });

    test('returns null if file does not exist', () {
      expect(fs.devToolsFileAsJson('test.json'), isNull);
    });

    test('returns null if file is not json', () {
      fs.file(path.join(FileSystemExtension.devToolsDir, 'test.txt'))
        ..createSync(recursive: true)
        ..writeAsStringSync('hello');
      expect(fs.devToolsFileAsJson('test.txt'), isNull);
    });

    test('returns json content with lastModifiedTime', () {
      final file = fs.file(
        path.join(FileSystemExtension.devToolsDir, 'test.json'),
      )..createSync(recursive: true);
      file.writeAsStringSync('{"key": "value"}');

      final jsonStr = fs.devToolsFileAsJson('test.json')!;
      final json = jsonDecode(jsonStr) as Map;
      expect(json['key'], 'value');
      expect(json['lastModifiedTime'], file.lastModifiedSync().toString());
    });
  });
}
