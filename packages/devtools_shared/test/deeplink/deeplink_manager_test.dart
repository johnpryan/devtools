// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:io';

import 'package:collection/collection.dart';
import 'package:devtools_shared/src/deeplink/_flutter_command.dart';
import 'package:devtools_shared/src/deeplink/deeplink_manager.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';
import 'package:unified_analytics/unified_analytics.dart';

void main() {
  group('DeeplinkManager', () {
    late StubbedDeeplinkManager manager;
    late Directory tmpDir;
    late Directory projectDir;
    late String resolvedProjectRoot;

    /// Creates a `.json` output file under `<resolvedProjectRoot>/build/deeplink_data/`.
    File createDeeplinkOutputFile(String fileName, String contents) {
      final deeplinkDataDir = Directory(
        path.join(resolvedProjectRoot, 'build', 'deeplink_data'),
      )..createSync(recursive: true);
      final jsonFile = File(path.join(deeplinkDataDir.path, fileName));
      jsonFile.writeAsStringSync(contents);
      return jsonFile;
    }

    setUp(() {
      DeeplinkManager.clearBuildOptionsCache();
      manager = StubbedDeeplinkManager();
      tmpDir = Directory.systemTemp.createTempSync('deeplink_manager_test_');
      projectDir = Directory(path.join(tmpDir.path, 'sample_app'))
        ..createSync();
      File(
        path.join(projectDir.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: sample_app\n');
      resolvedProjectRoot = path.normalize(
        projectDir.resolveSymbolicLinksSync(),
      );
    });

    tearDown(() {
      try {
        expect(
          manager.expectedCommands.isEmpty,
          true,
          reason:
              'stub does not receive expected command ${manager.expectedCommands}',
        );
      } finally {
        tmpDir.deleteSync(recursive: true);
      }
    });

    test('getBuildVariants calls flutter command correctly', () async {
      manager.expectedCommands.add(
        TestCommand(
          executable: manager.mockedFlutterBinary,
          arguments: <String>['analyze', '--android', '--list-build-variants'],
          workingDirectory: resolvedProjectRoot,
          result: ProcessResult(0, 0, r'''
Running Gradle task 'printBuildVariants'...                        10.4s
["debug","release","profile"]
            ''', ''),
        ),
      );
      final response = await manager.getAndroidBuildVariants(
        rootPath: projectDir.path,
      );
      expect(response[DeeplinkManager.kErrorField], isNull);
      expect(
        response[DeeplinkManager.kOutputJsonField],
        '["debug","release","profile"]',
      );
    });

    test(
      'getBuildVariants propagates parent IDE and analytics opt-out status',
      () async {
        manager.expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--list-build-variants',
            ],
            workingDirectory: resolvedProjectRoot,
            ide: 'VS-Code',
            suppressAnalytics: true,
            result: ProcessResult(0, 0, r'''
Running Gradle task 'printBuildVariants'...                        10.4s
["debug"]
            ''', ''),
          ),
        );
        final response = await manager.getAndroidBuildVariants(
          rootPath: projectDir.path,
          ide: 'VS-Code',
          suppressAnalytics: true,
        );
        expect(response[DeeplinkManager.kErrorField], isNull);
        expect(response[DeeplinkManager.kOutputJsonField], '["debug"]');
      },
    );

    test(
      'getBuildVariants return internal server error if command failed',
      () async {
        manager.expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--list-build-variants',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 1, '', 'unknown error'),
          ),
        );
        final response = await manager.getAndroidBuildVariants(
          rootPath: projectDir.path,
        );
        expect(
          response[DeeplinkManager.kErrorField],
          contains('unknown error'),
        );
      },
    );

    test('getAndroidAppLinkSettings calls flutter command correctly', () async {
      const json = '"some json"';
      const buildVariant = 'someVariant';
      final jsonFile = createDeeplinkOutputFile(
        'app-link-settings-$buildVariant.json',
        json,
      );
      manager.expectedCommands.addAll([
        TestCommand(
          executable: manager.mockedFlutterBinary,
          arguments: <String>['analyze', '--android', '--list-build-variants'],
          workingDirectory: resolvedProjectRoot,
          result: ProcessResult(0, 0, '''
Running Gradle task 'printBuildVariants'...                        10.4s
["$buildVariant"]
            ''', ''),
        ),
        TestCommand(
          executable: manager.mockedFlutterBinary,
          arguments: <String>[
            'analyze',
            '--android',
            '--output-app-link-settings',
            '--build-variant=$buildVariant',
          ],
          workingDirectory: resolvedProjectRoot,
          result: ProcessResult(0, 0, '''
Running Gradle task 'printBuildVariants'...                        10.4s
result saved in ${jsonFile.absolute.path}
            ''', ''),
        ),
      ]);
      await manager.getAndroidBuildVariants(rootPath: projectDir.path);
      final response = await manager.getAndroidAppLinkSettings(
        buildVariant: buildVariant,
        rootPath: projectDir.path,
      );
      expect(response[DeeplinkManager.kErrorField], isNull);
      expect(response[DeeplinkManager.kOutputJsonField], json);
    });

    test('getAndroidAppLinkSettings reuses cached variants across instances '
        'and resolved symlinks', () async {
      const json = '"some json"';
      const buildVariant = 'release';
      final jsonFile = createDeeplinkOutputFile(
        'app-link-settings-$buildVariant.json',
        json,
      );
      final symlinkToProject = Link(path.join(tmpDir.path, 'project_link'))
        ..createSync(projectDir.path);

      manager.expectedCommands.add(
        TestCommand(
          executable: manager.mockedFlutterBinary,
          arguments: <String>['analyze', '--android', '--list-build-variants'],
          workingDirectory: resolvedProjectRoot,
          result: ProcessResult(0, 0, '''
Running Gradle task 'printBuildVariants'...                        10.4s
["debug","release","profile"]
            ''', ''),
        ),
      );
      await manager.getAndroidBuildVariants(rootPath: symlinkToProject.path);

      final secondManager = StubbedDeeplinkManager()
        ..expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--output-app-link-settings',
              '--build-variant=$buildVariant',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, '''
Running Gradle task 'printBuildVariants'...                        10.4s
result saved in ${jsonFile.absolute.path}
            ''', ''),
          ),
        );
      final response = await secondManager.getAndroidAppLinkSettings(
        buildVariant: buildVariant,
        rootPath: '${projectDir.path}${Platform.pathSeparator}',
      );
      expect(secondManager.expectedCommands, isEmpty);
      expect(response[DeeplinkManager.kErrorField], isNull);
      expect(response[DeeplinkManager.kOutputJsonField], json);
    });

    test(
      'getIosUniversalLinkSettings calls flutter command correctly',
      () async {
        const json = '"some json"';
        const configuration = 'Debug Staging';
        const target = 'Notification Service';
        final jsonFile = createDeeplinkOutputFile(
          'universal-link-settings-$configuration-$target.json',
          json,
        );
        manager.expectedCommands.addAll([
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>['analyze', '--ios', '--list-build-options'],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, '''
{"configurations":["$configuration"],"targets":["$target"]}
            ''', ''),
          ),
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--ios',
              '--output-universal-link-settings',
              '--configuration=$configuration',
              '--target=$target',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, '''
result saved in ${jsonFile.absolute.path}
            ''', ''),
          ),
        ]);
        await manager.getIosBuildOptions(rootPath: projectDir.path);
        final response = await manager.getIosUniversalLinkSettings(
          configuration: configuration,
          target: target,
          rootPath: projectDir.path,
        );
        expect(response[DeeplinkManager.kErrorField], isNull);
        expect(response[DeeplinkManager.kOutputJsonField], json);
      },
    );

    test('getIosBuildOptions calls flutter command correctly', () async {
      manager.expectedCommands.add(
        TestCommand(
          executable: manager.mockedFlutterBinary,
          arguments: <String>['analyze', '--ios', '--list-build-options'],
          workingDirectory: resolvedProjectRoot,
          result: ProcessResult(0, 0, r'''
{"configurations":["Debug","Release","Profile"],"targets":["Runner","RunnerTests"]}
            ''', ''),
        ),
      );
      final response = await manager.getIosBuildOptions(
        rootPath: projectDir.path,
      );
      expect(response[DeeplinkManager.kErrorField], isNull);
      expect(
        response[DeeplinkManager.kOutputJsonField],
        '{"configurations":["Debug","Release","Profile"],"targets":["Runner","RunnerTests"]}',
      );
    });

    test(
      'returns error when project build options have not been parsed yet',
      () async {
        final androidResponse = await manager.getAndroidAppLinkSettings(
          rootPath: projectDir.path,
          buildVariant: 'debug',
        );
        expect(
          androidResponse[DeeplinkManager.kErrorField],
          allOf(
            contains('have not been parsed yet'),
            contains('https://github.com/flutter/devtools/issues'),
          ),
        );

        final iosResponse = await manager.getIosUniversalLinkSettings(
          rootPath: projectDir.path,
          configuration: 'Debug',
          target: 'Runner',
        );
        expect(
          iosResponse[DeeplinkManager.kErrorField],
          allOf(
            contains('have not been parsed yet'),
            contains('https://github.com/flutter/devtools/issues'),
          ),
        );
      },
    );

    test(
      'rejects unknown or invalid buildVariant in getAndroidAppLinkSettings',
      () async {
        manager.expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--list-build-variants',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, r'''
Running Gradle task 'printBuildVariants'...                        10.4s
["debug","release","profile"]
            ''', ''),
          ),
        );
        await manager.getAndroidBuildVariants(rootPath: projectDir.path);

        final unknownResponse = await manager.getAndroidAppLinkSettings(
          rootPath: projectDir.path,
          buildVariant: 'nonExistentVariant',
        );
        expect(
          unknownResponse[DeeplinkManager.kErrorField],
          allOf(
            contains('Unknown Android build variant'),
            contains('https://github.com/flutter/devtools/issues'),
          ),
        );

        for (final invalidVariant in <String>[
          'debug&echo',
          'debug --help',
          '-debug',
          'debug/../release',
        ]) {
          final response = await manager.getAndroidAppLinkSettings(
            rootPath: projectDir.path,
            buildVariant: invalidVariant,
          );
          expect(
            response[DeeplinkManager.kErrorField],
            allOf(
              contains('Invalid Android build variant'),
              contains('https://github.com/flutter/devtools/issues'),
            ),
            reason: invalidVariant,
          );
        }
      },
    );

    test(
      'rejects unknown or invalid configuration/target in getIosUniversalLinkSettings',
      () async {
        manager.expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>['analyze', '--ios', '--list-build-options'],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, r'''
{"configurations":["Debug","Release","Profile"],"targets":["Runner","RunnerTests"]}
            ''', ''),
          ),
        );
        await manager.getIosBuildOptions(rootPath: projectDir.path);

        final badConfigResponse = await manager.getIosUniversalLinkSettings(
          rootPath: projectDir.path,
          configuration: 'Debug&echo',
          target: 'Runner',
        );
        expect(
          badConfigResponse[DeeplinkManager.kErrorField],
          allOf(
            contains('Invalid iOS build configuration'),
            contains('https://github.com/flutter/devtools/issues'),
          ),
        );

        final unknownTargetResponse = await manager.getIosUniversalLinkSettings(
          rootPath: projectDir.path,
          configuration: 'Debug',
          target: 'Runner --help',
        );
        expect(
          unknownTargetResponse[DeeplinkManager.kErrorField],
          allOf(
            contains('Unknown iOS build configuration'),
            contains('https://github.com/flutter/devtools/issues'),
          ),
        );
      },
    );

    test(
      'filters disallowed build variants when populating Android cache',
      () async {
        manager.expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--list-build-variants',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(
              0,
              0,
              '["debug","bad&variant","bad|variant","../escape","-flag","release"]',
              '',
            ),
          ),
        );
        final listResponse = await manager.getAndroidBuildVariants(
          rootPath: projectDir.path,
        );
        expect(listResponse[DeeplinkManager.kErrorField], isNull);
        expect(
          listResponse[DeeplinkManager.kOutputJsonField],
          '["debug","release"]',
        );

        final rejectedResponse = await manager.getAndroidAppLinkSettings(
          rootPath: projectDir.path,
          buildVariant: 'bad&variant',
        );
        expect(
          rejectedResponse[DeeplinkManager.kErrorField],
          contains('Invalid Android build variant'),
        );
      },
    );

    test(
      'filters disallowed configurations and targets when populating iOS cache',
      () async {
        manager.expectedCommands.add(
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>['analyze', '--ios', '--list-build-options'],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(
              0,
              0,
              '{"configurations":["Debug","Bad&Config","%TEMP%"],'
                  '"targets":["Runner","Bad|Target","../Escape"]}',
              '',
            ),
          ),
        );
        final listResponse = await manager.getIosBuildOptions(
          rootPath: projectDir.path,
        );
        expect(listResponse[DeeplinkManager.kErrorField], isNull);
        expect(
          listResponse[DeeplinkManager.kOutputJsonField],
          '{"configurations":["Debug"],"targets":["Runner"]}',
        );

        final rejectedConfig = await manager.getIosUniversalLinkSettings(
          rootPath: projectDir.path,
          configuration: 'Bad&Config',
          target: 'Runner',
        );
        expect(
          rejectedConfig[DeeplinkManager.kErrorField],
          contains('Invalid iOS build configuration'),
        );

        final rejectedTarget = await manager.getIosUniversalLinkSettings(
          rootPath: projectDir.path,
          configuration: 'Debug',
          target: 'Bad|Target',
        );
        expect(
          rejectedTarget[DeeplinkManager.kErrorField],
          contains('Invalid iOS build configuration'),
        );
      },
    );

    test('returns error when workingDirectory does not exist', () async {
      final realManager = DeeplinkManager();
      final response = await realManager.getAndroidBuildVariants(
        rootPath: path.join(tmpDir.path, 'non_existent_dir'),
      );
      expect(
        response[DeeplinkManager.kErrorField],
        contains('directory does not exist'),
      );
    });

    test(
      'returns error when parsing Android build variants or iOS build options fails',
      () async {
        manager.expectedCommands.addAll([
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--list-build-variants',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, '[invalid json]', ''),
          ),
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>['analyze', '--ios', '--list-build-options'],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, '{invalid json}', ''),
          ),
        ]);

        final androidResponse = await manager.getAndroidBuildVariants(
          rootPath: projectDir.path,
        );
        expect(
          androidResponse[DeeplinkManager.kErrorField],
          contains('Failed to parse Android build variants'),
        );

        final iosResponse = await manager.getIosBuildOptions(
          rootPath: projectDir.path,
        );
        expect(
          iosResponse[DeeplinkManager.kErrorField],
          contains('Failed to parse iOS build options'),
        );
      },
    );

    group('output parsing and file confinement', () {
      /// Populates the Android build variant cache with `debug` and runs
      /// [DeeplinkManager.getAndroidAppLinkSettings] with [settingsStdout].
      Future<Map<String, Object?>> runAppLinkSettingsWithStdout(
        String settingsStdout, {
        String variantsStdout = '["debug"]',
      }) async {
        manager.expectedCommands.addAll([
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--list-build-variants',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, variantsStdout, ''),
          ),
          TestCommand(
            executable: manager.mockedFlutterBinary,
            arguments: <String>[
              'analyze',
              '--android',
              '--output-app-link-settings',
              '--build-variant=debug',
            ],
            workingDirectory: resolvedProjectRoot,
            result: ProcessResult(0, 0, settingsStdout, ''),
          ),
        ]);
        final variantsResponse = await manager.getAndroidBuildVariants(
          rootPath: projectDir.path,
        );
        expect(variantsResponse[DeeplinkManager.kErrorField], isNull);
        expect(variantsResponse[DeeplinkManager.kOutputJsonField], '["debug"]');
        return manager.getAndroidAppLinkSettings(
          rootPath: projectDir.path,
          buildVariant: 'debug',
        );
      }

      test('matches output from the last matching stdout line', () async {
        const json = '{"valid":true}';
        final validFile = createDeeplinkOutputFile(
          'app-link-settings-debug.json',
          json,
        );
        final spoofedFile = File(path.join(tmpDir.path, 'outside.json'))
          ..writeAsStringSync('{"spoofed":true}');

        final response = await runAppLinkSettingsWithStdout(
          'result saved in ${spoofedFile.absolute.path}\n'
          'result saved in ${validFile.absolute.path}\n',
          variantsStdout:
              '[WARNING] some log line with brackets\n'
              '["debug"]\n',
        );
        expect(response[DeeplinkManager.kErrorField], isNull);
        expect(response[DeeplinkManager.kOutputJsonField], json);
      });

      test('rejects output file outside build/deeplink_data', () async {
        final outsideFile = File(path.join(tmpDir.path, 'secret.json'))
          ..writeAsStringSync('{"secret":true}');

        final response = await runAppLinkSettingsWithStdout(
          'result saved in ${outsideFile.absolute.path}',
        );
        expect(
          response[DeeplinkManager.kErrorField],
          contains('Refusing to read deep link output file outside'),
        );
        expect(response[DeeplinkManager.kOutputJsonField], isNull);
      });

      test(
        'rejects output file using parent traversal out of build/deeplink_data',
        () async {
          final buildDir = Directory(path.join(resolvedProjectRoot, 'build'))
            ..createSync(recursive: true);
          Directory(path.join(buildDir.path, 'deeplink_data')).createSync();
          File(
            path.join(buildDir.path, 'escaped.json'),
          ).writeAsStringSync('{"escaped":true}');
          final traversalPath = path.join(
            resolvedProjectRoot,
            'build',
            'deeplink_data',
            '..',
            'escaped.json',
          );

          final response = await runAppLinkSettingsWithStdout(
            'result saved in $traversalPath',
          );
          expect(
            response[DeeplinkManager.kErrorField],
            contains('Refusing to read deep link output file outside'),
          );
        },
      );

      test(
        'rejects symlinked output file resolving outside build/deeplink_data',
        () async {
          final outsideFile = File(path.join(tmpDir.path, 'secret.json'))
            ..writeAsStringSync('{"secret":true}');
          final deeplinkDataDir = Directory(
            path.join(resolvedProjectRoot, 'build', 'deeplink_data'),
          )..createSync(recursive: true);
          final symlinkFile = Link(
            path.join(deeplinkDataDir.path, 'app-link-settings-debug.json'),
          )..createSync(outsideFile.path);

          final response = await runAppLinkSettingsWithStdout(
            'result saved in ${symlinkFile.path}',
          );
          expect(
            response[DeeplinkManager.kErrorField],
            contains('Refusing to read deep link output file outside'),
          );
        },
      );

      test(
        'rejects symlinked deeplink_data directory resolving outside project',
        () async {
          final externalDir = Directory(path.join(tmpDir.path, 'external_data'))
            ..createSync();
          File(
            path.join(externalDir.path, 'app-link-settings-debug.json'),
          ).writeAsStringSync('{"external":true}');
          final buildDir = Directory(path.join(resolvedProjectRoot, 'build'))
            ..createSync();
          final symlinkedDataDir = Link(
            path.join(buildDir.path, 'deeplink_data'),
          )..createSync(externalDir.path);

          final response = await runAppLinkSettingsWithStdout(
            'result saved in '
            '${path.join(symlinkedDataDir.path, 'app-link-settings-debug.json')}',
          );
          expect(
            response[DeeplinkManager.kErrorField],
            contains('Refusing to read deep link output file outside'),
          );
        },
      );

      test(
        'rejects symlink resolving to a non-json file inside build/deeplink_data',
        () async {
          final deeplinkDataDir = Directory(
            path.join(resolvedProjectRoot, 'build', 'deeplink_data'),
          )..createSync(recursive: true);
          final textFile = File(path.join(deeplinkDataDir.path, 'notes.txt'))
            ..writeAsStringSync('plain text');
          final symlinkFile = Link(
            path.join(deeplinkDataDir.path, 'app-link-settings-debug.json'),
          )..createSync(textFile.path);

          final response = await runAppLinkSettingsWithStdout(
            'result saved in ${symlinkFile.path}',
          );
          expect(
            response[DeeplinkManager.kErrorField],
            contains('Refusing to read deep link output file outside'),
          );
        },
      );

      test('rejects relative output file path', () async {
        final response = await runAppLinkSettingsWithStdout(
          'result saved in build/deeplink_data/app-link-settings-debug.json',
        );
        expect(
          response[DeeplinkManager.kErrorField],
          contains('must be an absolute local path'),
        );
      });
    });
  });

  group('DeeplinkManager.validateRootPath', () {
    late Directory tmpDir;

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('deeplink_root_smoke_test_');
    });

    tearDown(() {
      tmpDir.deleteSync(recursive: true);
    });

    test('delegates package directory validation and prefixes errors', () {
      final realProject = Directory(path.join(tmpDir.path, 'real_app'))
        ..createSync();
      File(
        path.join(realProject.path, 'pubspec.yaml'),
      ).writeAsStringSync('name: real_app\n');
      final symlinkProject = Link(path.join(tmpDir.path, 'link_app'))
        ..createSync(realProject.path);

      final valid = DeeplinkManager.validateRootPath(
        symlinkProject.path,
        environment: const <String, String>{},
      );
      expect(valid.error, isNull);
      expect(
        valid.resolvedPath,
        path.normalize(realProject.resolveSymbolicLinksSync()),
      );

      final missingPubspecDir = Directory(path.join(tmpDir.path, 'no_pubspec'))
        ..createSync();
      final missingPubspec = DeeplinkManager.validateRootPath(
        missingPubspecDir.path,
        environment: const <String, String>{},
      );
      expect(missingPubspec.resolvedPath, isNull);
      expect(
        missingPubspec.error,
        allOf(contains('Invalid project root path'), contains('pubspec.yaml')),
      );

      final relative = DeeplinkManager.validateRootPath(
        'relative/path',
        environment: const <String, String>{},
      );
      expect(relative.resolvedPath, isNull);
      expect(relative.error, contains('Invalid project root path'));
    });
  });

  group('DeeplinkManager build option allowlist', () {
    const disallowedInputs = <String>[
      '',
      '.',
      '..',
      'a..b',
      '-debug',
      '--help',
      'a"b',
      'a%b',
      'a!b',
      'a^b',
      'a&b',
      'a|b',
      'a<b',
      'a>b',
      'a(b',
      'a)b',
      'a;b',
      'a,b',
      'a=b',
      'a`b',
      r'a$b',
      r'a\b',
      'a/b',
      'a\rb',
      'a\nb',
      'a\x00b',
      'a\tb',
      "a'b",
      ' leading',
      'trailing ',
    ];

    test('isValidAndroidBuildVariant enforces strict allowlist', () {
      for (final valid in <String>[
        'debug',
        'release',
        'profile',
        'freeDebug',
        'staging_release',
        'flavor-1.0',
      ]) {
        expect(
          DeeplinkManager.isValidAndroidBuildVariant(valid),
          isTrue,
          reason: valid,
        );
      }

      for (final invalid in <String>[...disallowedInputs, 'debug variant']) {
        expect(
          DeeplinkManager.isValidAndroidBuildVariant(invalid),
          isFalse,
          reason: invalid,
        );
      }
    });

    test('isValidIosBuildOption enforces strict allowlist', () {
      for (final valid in <String>[
        'Debug',
        'Release',
        'Profile',
        'Debug-dev',
        'Debug Staging',
        'Runner',
        'RunnerTests',
        'Notification Service',
        'MyApp.Extension',
        'Target_1',
      ]) {
        expect(
          DeeplinkManager.isValidIosBuildOption(valid),
          isTrue,
          reason: valid,
        );
      }

      for (final invalid in disallowedInputs) {
        expect(
          DeeplinkManager.isValidIosBuildOption(invalid),
          isFalse,
          reason: invalid,
        );
      }
    });
  });

  group('DeeplinkManager.buildEnvironment', () {
    final manager = DeeplinkManager();
    // What `getEnvironment()` passes on when DevTools starts a sub-tool and no
    // IDE override applies: this process's root tool, or `devtools`.
    final inheritedRootTool = getEnvironment(
      currentTool: DashTool.devtools,
    )[DashEnvVar.tool.name];

    test('sets DASH__TOOL to the IDE that opened DevTools', () {
      for (final MapEntry(key: ide, value: tool) in {
        'VS-Code': DashTool.vscodePlugins,
        'vscode': DashTool.vscodePlugins,
        'IntelliJ-IDEA': DashTool.intellijPlugins,
        'intellijplugins': DashTool.intellijPlugins,
        'Android-Studio': DashTool.androidStudioPlugins,
        'androidstudio': DashTool.androidStudioPlugins,
      }.entries) {
        final environment = manager.buildEnvironment(
          ide: ide,
          suppressAnalytics: false,
        );
        expect(environment[DashEnvVar.tool.name], tool.label, reason: ide);
      }
    });

    test('uses the inherited root tool when there is no known IDE', () {
      expect(inheritedRootTool, isNotNull);
      for (final ide in [null, 'unknown-ide']) {
        final environment = manager.buildEnvironment(
          ide: ide,
          suppressAnalytics: false,
        );
        expect(environment[DashEnvVar.tool.name], inheritedRootTool);
      }
    });

    test('never passes on a shared component or an invalid label', () {
      final environment = manager.buildEnvironment(
        ide: 'VS-Code',
        suppressAnalytics: false,
      );
      expect(
        () => DashTool.fromLabel(environment[DashEnvVar.tool.name]!),
        returnsNormally,
      );
      expect(
        DashTool.fromLabel(environment[DashEnvVar.tool.name]!).canBeRootTool,
        isTrue,
      );
    });

    test('suppresses analytics when requested, even if inherited is false', () {
      // `dart test` runs under `dart`, which sets
      // DASH__SUPPRESS_ANALYTICS=false for its child processes.
      expect(
        manager.buildEnvironment(
          ide: null,
          suppressAnalytics: true,
        )[DashEnvVar.suppressAnalytics.name],
        'true',
      );
    });

    test('otherwise passes on the inherited suppression value', () {
      expect(
        manager.buildEnvironment(
          ide: null,
          suppressAnalytics: false,
        )[DashEnvVar.suppressAnalytics.name],
        areAnalyticsSuppressed().toString(),
      );
    });

    test('keeps the rest of the process environment', () {
      final environment = manager.buildEnvironment(
        ide: null,
        suppressAnalytics: false,
      );
      for (final MapEntry(:key, :value) in Platform.environment.entries) {
        if (key == DashEnvVar.tool.name ||
            key == DashEnvVar.suppressAnalytics.name) {
          continue;
        }
        expect(environment[key], value, reason: key);
      }
    });
    test(
      'merges extraEnvironment while preserving IDE and analytics overrides',
      () {
        final environment = manager.buildEnvironment(
          ide: 'vscode',
          suppressAnalytics: true,
          extraEnvironment: <String, String>{
            'FLUTTER_ROOT': r'C:\sdks\flutter',
            DashEnvVar.tool.name: 'other-tool',
            DashEnvVar.suppressAnalytics.name: 'false',
          },
        );
        expect(environment['FLUTTER_ROOT'], r'C:\sdks\flutter');
        expect(environment[DashEnvVar.tool.name], DashTool.vscodePlugins.label);
        expect(environment[DashEnvVar.suppressAnalytics.name], 'true');
      },
    );
  });
}

class StubbedDeeplinkManager extends DeeplinkManager {
  final expectedCommands = <TestCommand>[];
  String mockedFlutterBinary = 'somebinary';

  @override
  FlutterCommand buildFlutterCommand(List<String> flutterArguments) => (
    executable: mockedFlutterBinary,
    arguments: flutterArguments,
    extraEnvironment: const <String, String>{},
  );

  @override
  Future<ProcessResult> runProcess(
    String executable, {
    required List<String> arguments,
    required String workingDirectory,
    required String? ide,
    required bool suppressAnalytics,
    Map<String, String>? extraEnvironment,
  }) async {
    if (expectedCommands.isNotEmpty) {
      final expectedCommand = expectedCommands.removeAt(0);
      expect(executable, expectedCommand.executable);
      expect(
        const ListEquality<String>().equals(
          arguments,
          expectedCommand.arguments,
        ),
        isTrue,
      );
      expect(workingDirectory, expectedCommand.workingDirectory);
      expect(ide, expectedCommand.ide);
      expect(suppressAnalytics, expectedCommand.suppressAnalytics);
      return expectedCommand.result;
    }
    throw 'Received unexpected command: $executable ${arguments.join(' ')}';
  }
}

class TestCommand {
  const TestCommand({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
    this.ide,
    this.suppressAnalytics = false,
    required this.result,
  });
  final String executable;
  final List<String> arguments;
  final String workingDirectory;
  final String? ide;
  final bool suppressAnalytics;
  final ProcessResult result;

  @override
  String toString() {
    return '"$executable ${arguments.join(' ')}" (workingDirectory: $workingDirectory)';
  }
}
