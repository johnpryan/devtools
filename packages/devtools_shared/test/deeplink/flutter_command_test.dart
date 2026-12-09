// Copyright 2026 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'package:devtools_shared/src/deeplink/_flutter_command.dart';
import 'package:test/test.dart';

/// Builds the expected Windows Flutter SDK file paths under [root].
({
  String dartExe,
  String packageConfig,
  String snapshot,
  String flutterBat,
  Set<String> all,
})
windowsSdkFiles(String root) {
  final dartExe = '$root\\bin\\cache\\dart-sdk\\bin\\dart.exe';
  final packageConfig =
      '$root\\packages\\flutter_tools\\.dart_tool\\package_config.json';
  final snapshot = '$root\\bin\\cache\\flutter_tools.snapshot';
  final flutterBat = '$root\\bin\\flutter.bat';
  return (
    dartExe: dartExe,
    packageConfig: packageConfig,
    snapshot: snapshot,
    flutterBat: flutterBat,
    all: <String>{dartExe, packageConfig, snapshot, flutterBat},
  );
}

void main() {
  const sampleArgs = <String>['analyze', '--android', '--list-build-variants'];

  group('resolveFlutterRoot', () {
    test('handles executable ending with flutter without RangeError', () {
      expect(
        resolveFlutterRoot(
          environment: const <String, String>{},
          resolvedExecutable: '/usr/local/bin/flutter',
          isWindows: false,
        ),
        isNull,
      );
      expect(
        resolveFlutterRoot(
          environment: const <String, String>{},
          resolvedExecutable: r'C:\tools\flutter',
          isWindows: true,
          fileExists: (_) => false,
        ),
        isNull,
      );
    });

    test('resolves FLUTTER_ROOT case-insensitively on Windows', () {
      expect(
        resolveFlutterRoot(
          environment: const <String, String>{
            'flutter_root': r'C:\sdks\flutter',
          },
          resolvedExecutable: r'C:\dart-sdk\bin\dart.exe',
          isWindows: true,
          fileExists: (_) => false,
        ),
        r'C:\sdks\flutter',
      );
    });

    test('ignores filesystem root as embedded Dart SDK candidate', () {
      expect(
        resolveFlutterRoot(
          environment: const <String, String>{},
          resolvedExecutable: r'C:\bin\cache\dart-sdk\bin\dart.exe',
          isWindows: true,
          fileExists: (_) => false,
        ),
        isNull,
      );
      expect(
        resolveFlutterRoot(
          environment: const <String, String>{},
          resolvedExecutable: '/bin/cache/dart-sdk/bin/dart',
          isWindows: false,
        ),
        isNull,
      );
    });
  });

  group('buildFlutterCommand', () {
    test('uses dart.exe and snapshot on Windows when FLUTTER_ROOT is set', () {
      const flutterRoot = r'C:\sdks\flutter';
      final sdk = windowsSdkFiles(flutterRoot);

      final command = buildFlutterCommand(
        sampleArgs,
        environment: const <String, String>{'FLUTTER_ROOT': flutterRoot},
        resolvedExecutable: r'C:\dart-sdk\bin\dart.exe',
        isWindows: true,
        fileExists: sdk.all.contains,
      );

      expect(command.executable, sdk.dartExe);
      expect(command.arguments, <String>[
        '--packages=${sdk.packageConfig}',
        sdk.snapshot,
        ...sampleArgs,
      ]);
      expect(command.extraEnvironment, const <String, String>{
        'FLUTTER_ROOT': flutterRoot,
      });
    });

    test(
      'detects custom Flutter SDK folder from embedded dart.exe on Windows',
      () {
        const flutterRoot = r'C:\src\my_custom_sdk';
        final sdk = windowsSdkFiles(flutterRoot);

        final command = buildFlutterCommand(
          const <String>['analyze', '--ios', '--list-build-options'],
          environment: const <String, String>{},
          resolvedExecutable: sdk.dartExe,
          isWindows: true,
          fileExists: sdk.all.contains,
        );

        expect(command.executable, sdk.dartExe);
        expect(command.arguments, <String>[
          '--packages=${sdk.packageConfig}',
          sdk.snapshot,
          'analyze',
          '--ios',
          '--list-build-options',
        ]);
        expect(command.extraEnvironment, const <String, String>{
          'FLUTTER_ROOT': flutterRoot,
        });
      },
    );

    test(
      'resolves Flutter root from absolute PATH entries with trailing backslash on Windows',
      () {
        const flutterRoot = r'C:\tools\flutter';
        final sdk = windowsSdkFiles(flutterRoot);

        final command = buildFlutterCommand(
          sampleArgs,
          environment: const <String, String>{
            'Path':
                r'.;relative\bin;\\unc\share\bin;\rootrel\bin;"C:\tools\flutter\bin\"',
          },
          resolvedExecutable: r'C:\dart-sdk\bin\dart.exe',
          isWindows: true,
          fileExists: sdk.all.contains,
        );

        expect(command.executable, sdk.dartExe);
        expect(command.arguments.first, '--packages=${sdk.packageConfig}');
        expect(command.extraEnvironment['FLUTTER_ROOT'], flutterRoot);
      },
    );

    test('skips non-bin shim PATH entries on Windows', () {
      const shimFlutterBat = r'C:\Users\alice\scoop\shims\flutter.bat';
      final existingFiles = <String>{shimFlutterBat};

      expect(
        resolveFlutterRoot(
          environment: const <String, String>{
            'Path': r'C:\Users\alice\scoop\shims',
          },
          resolvedExecutable: r'C:\dart-sdk\bin\dart.exe',
          isWindows: true,
          fileExists: existingFiles.contains,
        ),
        isNull,
      );

      final command = buildFlutterCommand(
        sampleArgs,
        environment: const <String, String>{
          'Path': r'C:\Users\alice\scoop\shims',
        },
        resolvedExecutable: r'C:\dart-sdk\bin\dart.exe',
        isWindows: true,
        fileExists: existingFiles.contains,
      );
      expect(command.executable, 'flutter.bat');
      expect(command.arguments, sampleArgs);
      expect(command.extraEnvironment, isEmpty);
    });

    test('falls back to flutter.bat on Windows when snapshot is absent', () {
      const flutterRoot = r'C:\sdks\flutter';
      final command = buildFlutterCommand(
        sampleArgs,
        environment: const <String, String>{'FLUTTER_ROOT': flutterRoot},
        resolvedExecutable: r'C:\dart-sdk\bin\dart.exe',
        isWindows: true,
        fileExists: (_) => false,
      );

      expect(command.executable, r'C:\sdks\flutter\bin\flutter.bat');
      expect(command.arguments, sampleArgs);
      expect(command.extraEnvironment, isEmpty);
    });

    test('uses flutter binary on POSIX', () {
      const flutterRoot = '/opt/sdks/flutter';
      final command = buildFlutterCommand(
        sampleArgs,
        environment: const <String, String>{'FLUTTER_ROOT': flutterRoot},
        resolvedExecutable: '/usr/bin/dart',
        isWindows: false,
        fileExists: (_) => true,
      );

      expect(command.executable, '/opt/sdks/flutter/bin/flutter');
      expect(command.arguments, sampleArgs);
      expect(command.extraEnvironment, isEmpty);
    });

    test('falls back to bare flutter on POSIX when root is unknown', () {
      final command = buildFlutterCommand(
        sampleArgs,
        environment: const <String, String>{},
        resolvedExecutable: '/usr/bin/dart',
        isWindows: false,
      );

      expect(command.executable, 'flutter');
      expect(command.arguments, sampleArgs);
      expect(command.extraEnvironment, isEmpty);
    });
  });
}
