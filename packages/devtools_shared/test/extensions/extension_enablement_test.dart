// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:io';

import 'package:devtools_shared/devtools_extensions.dart';
import 'package:devtools_shared/devtools_extensions_io.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  group('$DevToolsOptions', () {
    late DevToolsOptions options;
    late Directory tmpDir;
    late Uri optionsUri;

    setUp(() {
      options = DevToolsOptions();
      tmpDir = Directory.current.createTempSync();
      optionsUri = Uri.file(p.join(tmpDir.path, devtoolsOptionsFileName));
    });

    tearDown(() {
      options = DevToolsOptions();
      tmpDir.deleteSync(recursive: true);
    });

    File optionsFileFromTmp() {
      final tmpFiles = tmpDir.listSync();
      expect(tmpFiles, isNotEmpty);
      final optionsFile = File.fromUri(optionsUri);
      expect(optionsFile.existsSync(), isTrue);
      return optionsFile;
    }

    test('extensionEnabledState creates options file when none exists', () {
      expect(tmpDir.listSync(), isEmpty);
      options.lookupExtensionEnabledState(
        devtoolsOptionsUri: optionsUri,
        extensionName: 'foo',
      );
      final file = optionsFileFromTmp();
      expect(file.readAsStringSync(), '''
description: This file stores settings for Dart & Flutter DevTools.
documentation: https://docs.flutter.dev/tools/devtools/extensions#configure-extension-enablement-states
extensions:
''');
    });

    test('can write to options file', () {
      options.setExtensionEnabledState(
        devtoolsOptionsUri: optionsUri,
        extensionName: 'foo',
        enable: true,
      );
      final file = optionsFileFromTmp();
      expect(file.readAsStringSync(), '''
description: This file stores settings for Dart & Flutter DevTools.
documentation: https://docs.flutter.dev/tools/devtools/extensions#configure-extension-enablement-states
extensions:
  - foo: true''');
    });

    test('can read from options file', () {
      options.setExtensionEnabledState(
        devtoolsOptionsUri: optionsUri,
        extensionName: 'foo',
        enable: true,
      );
      options.setExtensionEnabledState(
        devtoolsOptionsUri: optionsUri,
        extensionName: 'bar',
        enable: false,
      );
      final file = optionsFileFromTmp();
      expect(file.readAsStringSync(), '''
description: This file stores settings for Dart & Flutter DevTools.
documentation: https://docs.flutter.dev/tools/devtools/extensions#configure-extension-enablement-states
extensions:
  - foo: true
  - bar: false''');

      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'foo',
        ),
        ExtensionEnabledState.enabled,
      );
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'bar',
        ),
        ExtensionEnabledState.disabled,
      );
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'baz',
        ),
        ExtensionEnabledState.none,
      );
    });

    test('isolates enablement state by packageName', () {
      options.setExtensionEnabledState(
        devtoolsOptionsUri: optionsUri,
        extensionName: 'provider',
        packageName: 'provider',
        enable: true,
      );

      // Legitimate provider matches
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'provider',
          packageName: 'provider',
        ),
        ExtensionEnabledState.enabled,
      );

      // Spoofed package does not inherit provider's enablement
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'provider',
          packageName: 'bad_pkg',
        ),
        ExtensionEnabledState.none,
      );

      // Custom package with custom tool name writes and reads cleanly using packageName
      options.setExtensionEnabledState(
        devtoolsOptionsUri: optionsUri,
        extensionName: 'custom_tool',
        packageName: 'custom_pkg',
        enable: true,
      );
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'custom_tool',
          packageName: 'custom_pkg',
        ),
        ExtensionEnabledState.enabled,
      );

      final file = optionsFileFromTmp();
      expect(file.readAsStringSync(), '''
description: This file stores settings for Dart & Flutter DevTools.
documentation: https://docs.flutter.dev/tools/devtools/extensions#configure-extension-enablement-states
extensions:
  - provider: true
  - custom_pkg: true''');
    });

    test(
      'returns error and does not create parent directory when parent does not '
      'exist',
      () {
        final missingParentDir = Directory(
          p.join(tmpDir.path, 'missing_parent'),
        );
        final missingOptionsUri = Uri.file(
          p.join(missingParentDir.path, devtoolsOptionsFileName),
        );
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: missingOptionsUri,
            extensionName: 'foo',
          ),
          ExtensionEnabledState.error,
        );
        expect(
          options.setExtensionEnabledState(
            devtoolsOptionsUri: missingOptionsUri,
            extensionName: 'foo',
            enable: true,
          ),
          ExtensionEnabledState.error,
        );
        expect(missingParentDir.existsSync(), isFalse);
      },
    );

    test(
      'returns error and does not follow symlink when devtools_options.yaml is '
      'a symlink',
      () {
        final targetFile = File(p.join(tmpDir.path, 'target.yaml'))
          ..writeAsStringSync('original');
        final brokenTargetFile = File(
          p.join(tmpDir.path, 'broken_target.yaml'),
        );

        final optionsLink = Link(p.join(tmpDir.path, devtoolsOptionsFileName))
          ..createSync(targetFile.path);
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
          ),
          ExtensionEnabledState.error,
        );
        expect(
          options.setExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
            enable: true,
          ),
          ExtensionEnabledState.error,
        );
        expect(targetFile.readAsStringSync(), 'original');

        optionsLink
          ..deleteSync()
          ..createSync(brokenTargetFile.path);
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
          ),
          ExtensionEnabledState.error,
        );
        expect(
          options.setExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
            enable: true,
          ),
          ExtensionEnabledState.error,
        );
        expect(brokenTargetFile.existsSync(), isFalse);
      },
    );

    test(
      'createIfAbsent: false returns none without creating options file',
      () {
        expect(tmpDir.listSync(), isEmpty);
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
            createIfAbsent: false,
          ),
          ExtensionEnabledState.none,
        );
        expect(File.fromUri(optionsUri).existsSync(), isFalse);
        expect(tmpDir.listSync(), isEmpty);
      },
    );

    test('createIfAbsent: false still returns error for missing parent or '
        'symlink', () {
      final missingParentUri = Uri.file(
        p.join(tmpDir.path, 'does_not_exist', devtoolsOptionsFileName),
      );
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: missingParentUri,
          extensionName: 'foo',
          createIfAbsent: false,
        ),
        ExtensionEnabledState.error,
      );

      final targetFile = File(p.join(tmpDir.path, 'target.yaml'))
        ..writeAsStringSync('extensions:\n  - foo: true\n');
      Link(
        p.join(tmpDir.path, devtoolsOptionsFileName),
      ).createSync(targetFile.path);
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'foo',
          createIfAbsent: false,
        ),
        ExtensionEnabledState.error,
      );
    });

    test('fails closed with error on empty or malformed YAML', () {
      final optionsFile = File.fromUri(optionsUri);
      final malformedContents = <String, String>{
        'empty file': '',
        'comments only': '# just a comment\n',
        'invalid yaml syntax': 'extensions: [unclosed',
        'top-level list': '- foo: true\n',
        'top-level scalar': 'true\n',
        'non-list extensions': 'extensions: true\n',
        'map extensions': 'extensions:\n  foo: true\n',
        'non-map list item': 'extensions:\n  - foo\n',
        'empty map list item': 'extensions:\n  - {}\n',
        'multi-key map list item':
            'extensions:\n  - foo: true\n    bar: false\n',
      };

      for (final entry in malformedContents.entries) {
        optionsFile.writeAsStringSync(entry.value, flush: true);
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
            createIfAbsent: false,
          ),
          ExtensionEnabledState.error,
          reason: 'Expected error for ${entry.key} (createIfAbsent: false)',
        );
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
          ),
          ExtensionEnabledState.error,
          reason: 'Expected error for ${entry.key} (createIfAbsent: true)',
        );
        expect(
          options.setExtensionEnabledState(
            devtoolsOptionsUri: optionsUri,
            extensionName: 'foo',
            enable: true,
          ),
          ExtensionEnabledState.error,
          reason: 'Expected setExtensionEnabledState error for ${entry.key}',
        );
      }
    });

    test('non-boolean extension value returns none (not enabled)', () {
      File.fromUri(optionsUri).writeAsStringSync('''
extensions:
  - foo: "true"
  - bar: 1
  - baz:
''', flush: true);
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'foo',
          createIfAbsent: false,
        ),
        ExtensionEnabledState.none,
      );
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'bar',
          createIfAbsent: false,
        ),
        ExtensionEnabledState.none,
      );
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'baz',
          createIfAbsent: false,
        ),
        ExtensionEnabledState.none,
      );
    });

    test('rejects invalid devtoolsOptionsUri and directory targets', () {
      final invalidUris = [
        Uri.parse('https://example.com/$devtoolsOptionsFileName'),
        Uri.parse('file://remotehost/share/$devtoolsOptionsFileName'),
        Uri.file(p.join(tmpDir.path, 'other.yaml')),
        Uri.file(p.join(tmpDir.path, '$devtoolsOptionsFileName.bak')),
        optionsUri.replace(query: 'a=1'),
        optionsUri.replace(fragment: 'frag'),
      ];

      for (final uri in invalidUris) {
        expect(
          DevToolsOptions.resolveOptionsFilePath(uri),
          isNull,
          reason: 'Expected $uri to be rejected by resolveOptionsFilePath',
        );
        expect(
          options.lookupExtensionEnabledState(
            devtoolsOptionsUri: uri,
            extensionName: 'foo',
            createIfAbsent: false,
          ),
          ExtensionEnabledState.error,
          reason: 'Expected $uri to return error',
        );
        expect(
          options.setExtensionEnabledState(
            devtoolsOptionsUri: uri,
            extensionName: 'foo',
            enable: true,
          ),
          ExtensionEnabledState.error,
          reason: 'Expected setExtensionEnabledState($uri) to return error',
        );
      }

      // A directory named devtools_options.yaml must also be rejected.
      Directory.fromUri(optionsUri).createSync();
      expect(DevToolsOptions.resolveOptionsFilePath(optionsUri), isNull);
      expect(
        options.lookupExtensionEnabledState(
          devtoolsOptionsUri: optionsUri,
          extensionName: 'foo',
          createIfAbsent: false,
        ),
        ExtensionEnabledState.error,
      );
    });
  });
}
