// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:unified_analytics/unified_analytics.dart';

import '../utils/io_file_utils.dart';

/// Manages invoking Flutter CLI deep link analysis commands for Android and iOS
/// projects.
class DeeplinkManager {
  /// Allowlist for Android build variant names (e.g. `debug`, `freeRelease`,
  /// `dev_staging-debug`, `v1.0Debug`).
  static final _androidBuildVariantAllowlistRegex = RegExp(
    r'^[A-Za-z0-9._-]+$',
  );

  /// Allowlist for iOS Xcode configuration and target names (e.g. `Debug`,
  /// `Debug-dev`, `Runner`, `Notification Service`).
  static final _iosBuildOptionAllowlistRegex = RegExp(r'^[A-Za-z0-9._ -]+$');

  /// A regex to retrieve the json part from the stdout of Android analyzer.
  ///
  /// Example stdout:
  ///
  /// Running Gradle task 'printBuildVariants'...                        10.4s
  /// ["debug","release","profile"]
  static final _androidBuildVariantJsonRegex = RegExp(r'(\[.*\])');

  /// A regex to retrieve the json part of the stdout of iOS analyzer.
  ///
  /// Example stdout:
  ///
  /// {"configurations":["Debug","Release","Profile"],"targets":["Runner","RunnerTests"]}
  static final _iosBuildOptionsJsonRegex = RegExp(r'({.*})');

  /// The key to retrieve error message from the returning map of this class's
  /// APIs.
  static const kErrorField = 'error';

  /// The key to retrieve output json from the returning map of this class's
  /// APIs.
  static const kOutputJsonField = 'json';

  /// Cached Android build variants keyed by canonicalized symlink-resolved
  /// project root path.
  ///
  /// Populated by [getAndroidBuildVariants] and used to validate `buildVariant`
  /// in [getAndroidAppLinkSettings].
  static final _androidBuildVariantsCache = <String, Set<String>>{};

  /// Cached iOS Xcode build options keyed by canonicalized symlink-resolved
  /// project root path.
  ///
  /// Populated by [getIosBuildOptions] and used to validate `configuration` and
  /// `target` in [getIosUniversalLinkSettings].
  static final _iosBuildOptionsCache =
      <String, ({Set<String> configurations, Set<String> targets})>{};

  /// Clears the cached Android build variants and iOS build options.
  @visibleForTesting
  static void clearBuildOptionsCache() {
    _androidBuildVariantsCache.clear();
    _iosBuildOptionsCache.clear();
  }

  /// Returns whether [value] is a valid Android build variant name.
  ///
  /// Rejects empty values, leading `-`, path traversal sequences (`..` or `.`),
  /// and any character outside `[A-Za-z0-9._-]`.
  @visibleForTesting
  static bool isValidAndroidBuildVariant(String value) =>
      _isValidBuildOption(value);

  /// Returns whether [value] is a valid iOS Xcode configuration or target name.
  ///
  /// Rejects empty values, leading or trailing whitespace, leading `-`, path
  /// traversal sequences (`..` or `.`), and any character outside
  /// `[A-Za-z0-9._ -]`.
  @visibleForTesting
  static bool isValidIosBuildOption(String value) =>
      _isValidBuildOption(value, allowSpaces: true);

  /// Shared allowlist check for Android build variants and iOS build options.
  static bool _isValidBuildOption(String value, {bool allowSpaces = false}) {
    if (value.isEmpty ||
        value.trim() != value ||
        value.startsWith('-') ||
        value == '.' ||
        value.contains('..')) {
      return false;
    }
    final regex = allowSpaces
        ? _iosBuildOptionAllowlistRegex
        : _androidBuildVariantAllowlistRegex;
    return regex.hasMatch(value);
  }

  /// Validates that [rootPath] is an existing local absolute directory path
  /// containing a `pubspec.yaml`, and is not a UNC path, filesystem root, or
  /// the user's home directory (or an ancestor of it).
  ///
  /// Returns the symlink-resolved directory path if valid, or an error message
  /// if [rootPath] must be rejected.
  @visibleForTesting
  static ({String? resolvedPath, String? error}) validateRootPath(
    String rootPath, {
    Map<String, String>? environment,
  }) {
    final (:resolvedPath, :error) = validateLocalPackageDirectory(
      rootPath,
      environment: environment,
    );
    if (resolvedPath == null) {
      return (
        resolvedPath: null,
        error: 'Invalid project root path "$rootPath": $error',
      );
    }
    return (resolvedPath: resolvedPath, error: null);
  }

  /// Mappings from case-insensitive IDE query parameter values to the
  /// [DashTool] that should be reported as the root tool of the `flutter`
  /// processes DevTools starts for that IDE.
  ///
  /// Contains multiple spelling and format variations (with/without hyphens
  /// or suffixes) passed by different IDE integrations to ensure O(1) lookup.
  static const _ideToDashTool = <String, DashTool>{
    'vs-code': DashTool.vscodePlugins,
    'vscode': DashTool.vscodePlugins,
    'vscodeplugins': DashTool.vscodePlugins,
    'intellij-idea': DashTool.intellijPlugins,
    'intellij': DashTool.intellijPlugins,
    'intellijplugins': DashTool.intellijPlugins,
    'android-studio': DashTool.androidStudioPlugins,
    'androidstudio': DashTool.androidStudioPlugins,
    'androidstudioplugins': DashTool.androidStudioPlugins,
  };

  /// A regex to retrieve the file path from the stdout of iOS or Android
  /// analyzers.
  ///
  /// Example stdout:
  ///
  /// result saved in /path/to/json/file.json
  static final _outputFilePathRegex = RegExp(r'result saved in (.+\.json)\s*$');

  @visibleForTesting
  Future<ProcessResult> runProcess(
    String executable, {
    required List<String> arguments,
    required String workingDirectory,
    required String? ide,
    required bool suppressAnalytics,
  }) {
    return Process.run(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: buildEnvironment(
        ide: ide,
        suppressAnalytics: suppressAnalytics,
      ),
    );
  }

  /// Returns the environment for a `flutter` process that DevTools starts.
  ///
  /// Uses `getEnvironment()` from `package:unified_analytics`, which sets
  /// `DASH__SUPPRESS_ANALYTICS` and passes on the root tool from this
  /// process's `DASH__TOOL` (falling back to `devtools`). If [ide] names a
  /// known IDE, its [DashTool] overrides `DASH__TOOL`, because the IDE that
  /// opened DevTools is the user's entry point for this request.
  ///
  /// If [suppressAnalytics] is true, analytics are always suppressed.
  /// `getEnvironment()` alone would let an inherited
  /// `DASH__SUPPRESS_ANALYTICS=false` (which `dart` sets for the processes it
  /// starts) win over it.
  // TODO(https://github.com/dart-lang/tools/issues/2803): Pass the IDE as a
  // `fallbackRootTool` to `getEnvironment()` once it supports one.
  @visibleForTesting
  Map<String, String> buildEnvironment({
    required String? ide,
    required bool suppressAnalytics,
  }) {
    final ideTool = ide == null ? null : _ideToDashTool[ide.toLowerCase()];
    return {
      ...getEnvironment(
        currentTool: DashTool.devtools,
        suppressAnalytics: suppressAnalytics,
      ),
      if (ideTool != null) DashEnvVar.tool.name: ideTool.label,
      if (suppressAnalytics) DashEnvVar.suppressAnalytics.name: 'true',
    };
  }

  @visibleForTesting
  String getFlutterBinary() {
    // FLUTTER_ROOT can be set by Dart-Code VSCode extension or dart shell
    // script shipped with flutter sdk.
    var flutterRoot = Platform.environment['FLUTTER_ROOT'];
    if (flutterRoot == null) {
      // Attempt to find flutter root from dart binary path.
      final dartPathSegments = path.split(Platform.resolvedExecutable);
      final flutterFolderSegmentIndex = dartPathSegments.lastIndexOf('flutter');
      if (flutterFolderSegmentIndex != -1 &&
          dartPathSegments[flutterFolderSegmentIndex + 1] == 'bin') {
        flutterRoot = path.joinAll(
          dartPathSegments.sublist(0, flutterFolderSegmentIndex + 1),
        );
      }
    }
    if (flutterRoot == null) {
      // Fallback to use flutter from PATH.
      return Platform.isWindows ? 'flutter.bat' : 'flutter';
    }
    return path.join(
      flutterRoot,
      'bin',
      Platform.isWindows ? 'flutter.bat' : 'flutter',
    );
  }

  /// Runs a Flutter CLI command and returns the first capture group from the
  /// last line of stdout matching [outputMatcher].
  Future<String> _runFlutterCommand(
    List<String> arguments, {
    required String workingDirectory,
    required RegExp outputMatcher,
    String? ide,
    bool suppressAnalytics = false,
  }) async {
    final flutterPath = getFlutterBinary();
    final result = await runProcess(
      flutterPath,
      arguments: arguments,
      workingDirectory: workingDirectory,
      ide: ide,
      suppressAnalytics: suppressAnalytics,
    );
    if (result.exitCode != 0) {
      throw _FlutterProcessError(
        'Flutter command exit with non-zero error code ${result.exitCode}\n${result.stderr}',
      );
    }
    final stdout = result.stdout as String;
    for (final line in LineSplitter.split(stdout).toList().reversed) {
      final match = outputMatcher.firstMatch(line);
      if (match != null) {
        return match.group(1)!;
      }
    }
    throw _FlutterProcessError("Can't parse output: $stdout");
  }

  /// Converts a Flutter command error into the API error map format.
  Map<String, Object?> _handleRunFlutterError(Object error) {
    final message = error is _FlutterProcessError
        ? error.message
        : error.toString();
    return <String, String?>{kErrorField: message};
  }

  /// Reads the JSON output file at [filePath] after verifying that its
  /// symlink-resolved location is a `.json` file inside
  /// `<resolvedRootPath>/build/deeplink_data`.
  Future<Map<String, Object?>> _handleReadJsonFile(
    String filePath, {
    required String resolvedRootPath,
  }) async {
    if (!isValidLocalAbsolutePath(filePath)) {
      return <String, String?>{
        kErrorField:
            'Invalid deep link output file path "$filePath": must be an '
            'absolute local path.',
      };
    }

    final file = File(filePath);
    if (!file.existsSync()) {
      return <String, String?>{
        kErrorField: 'Deep link output file does not exist: "$filePath".',
      };
    }

    final String resolvedFilePath;
    try {
      resolvedFilePath = path.normalize(file.resolveSymbolicLinksSync());
    } on FileSystemException catch (e) {
      return <String, String?>{
        kErrorField: 'Failed to resolve deep link output file "$filePath": $e',
      };
    }

    final expectedDirPath = path.normalize(
      path.join(resolvedRootPath, 'build', 'deeplink_data'),
    );
    if (!path.isWithin(expectedDirPath, resolvedFilePath) ||
        path.extension(resolvedFilePath).toLowerCase() != '.json') {
      return <String, String?>{
        kErrorField:
            'Refusing to read deep link output file outside '
            '"$expectedDirPath": "$filePath".',
      };
    }

    try {
      final contents = await File(resolvedFilePath).readAsString();
      return await _handleJsonOutput(contents);
    } on FileSystemException catch (e) {
      return <String, String?>{
        kErrorField: 'Failed to read deep link output file "$filePath": $e',
      };
    }
  }

  /// Wraps [jsonOutput] in the API output map format after verifying it can be
  /// JSON-encoded.
  Future<Map<String, Object?>> _handleJsonOutput(String jsonOutput) async {
    try {
      jsonEncode(jsonOutput);
    } on Error catch (e) {
      return <String, String?>{kErrorField: e.toString()};
    }
    return <String, String?>{kOutputJsonField: jsonOutput};
  }

  /// Lists available Android build variants for the Flutter project at
  /// [rootPath] and caches validated variant names for subsequent calls to
  /// [getAndroidAppLinkSettings].
  Future<Map<String, Object?>> getAndroidBuildVariants({
    required String rootPath,
    String? ide,
    bool suppressAnalytics = false,
  }) async {
    final (:resolvedPath, :error) = validateRootPath(rootPath);
    if (resolvedPath == null) {
      return <String, String?>{kErrorField: error};
    }
    final cacheKey = path.canonicalize(resolvedPath);
    try {
      final jsonOutput = await _runFlutterCommand(
        <String>['analyze', '--android', '--list-build-variants'],
        workingDirectory: resolvedPath,
        outputMatcher: _androidBuildVariantJsonRegex,
        ide: ide,
        suppressAnalytics: suppressAnalytics,
      );
      final String sanitizedOutput;
      try {
        final variants = (jsonDecode(jsonOutput) as List).cast<String>();
        final validVariants = variants
            .where(isValidAndroidBuildVariant)
            .toList();
        _androidBuildVariantsCache[cacheKey] = validVariants.toSet();
        sanitizedOutput = validVariants.length == variants.length
            ? jsonOutput
            : jsonEncode(validVariants);
      } on Object catch (e) {
        return <String, String?>{
          kErrorField: 'Failed to parse Android build variants: $e',
        };
      }
      return await _handleJsonOutput(sanitizedOutput);
    } on Object catch (e) {
      return _handleRunFlutterError(e);
    }
  }

  /// Suffix appended to unexpected validation error messages.
  static const _fileIssueMessage =
      'This should not happen; please file an issue at '
      'https://github.com/flutter/devtools/issues.';

  /// Retrieves Android app link settings for [buildVariant] in the Flutter
  /// project at [rootPath].
  Future<Map<String, Object?>> getAndroidAppLinkSettings({
    required String rootPath,
    required String buildVariant,
    String? ide,
    bool suppressAnalytics = false,
  }) async {
    final (:resolvedPath, :error) = validateRootPath(rootPath);
    if (resolvedPath == null) {
      return <String, String?>{kErrorField: error};
    }
    if (!isValidAndroidBuildVariant(buildVariant)) {
      return <String, String?>{
        kErrorField:
            'Invalid Android build variant "$buildVariant" for "$rootPath". '
            '$_fileIssueMessage',
      };
    }
    final cacheKey = path.canonicalize(resolvedPath);
    final validVariants = _androidBuildVariantsCache[cacheKey];
    if (validVariants == null) {
      return <String, String?>{
        kErrorField:
            'Android build variants for "$rootPath" have not been parsed yet. '
            '$_fileIssueMessage',
      };
    }
    if (!validVariants.contains(buildVariant)) {
      return <String, String?>{
        kErrorField:
            'Unknown Android build variant "$buildVariant" for "$rootPath". '
            '$_fileIssueMessage',
      };
    }
    try {
      final outputFilePath = await _runFlutterCommand(
        <String>[
          'analyze',
          '--android',
          '--output-app-link-settings',
          '--build-variant=$buildVariant',
        ],
        workingDirectory: resolvedPath,
        outputMatcher: _outputFilePathRegex,
        ide: ide,
        suppressAnalytics: suppressAnalytics,
      );
      return await _handleReadJsonFile(
        outputFilePath,
        resolvedRootPath: resolvedPath,
      );
    } on Object catch (e) {
      return _handleRunFlutterError(e);
    }
  }

  /// Lists available iOS Xcode build options for the Flutter project at
  /// [rootPath] and caches validated configuration and target names for
  /// subsequent calls to [getIosUniversalLinkSettings].
  Future<Map<String, Object?>> getIosBuildOptions({
    required String rootPath,
    String? ide,
    bool suppressAnalytics = false,
  }) async {
    final (:resolvedPath, :error) = validateRootPath(rootPath);
    if (resolvedPath == null) {
      return <String, String?>{kErrorField: error};
    }
    final cacheKey = path.canonicalize(resolvedPath);
    try {
      final jsonOutput = await _runFlutterCommand(
        <String>['analyze', '--ios', '--list-build-options'],
        workingDirectory: resolvedPath,
        outputMatcher: _iosBuildOptionsJsonRegex,
        ide: ide,
        suppressAnalytics: suppressAnalytics,
      );
      final String sanitizedOutput;
      try {
        final decoded = jsonDecode(jsonOutput);
        if (decoded is! Map<String, Object?>) {
          throw const FormatException('Expected a JSON object.');
        }
        final rawConfigurations =
            (decoded['configurations'] as List?)?.cast<String>() ??
            const <String>[];
        final rawTargets =
            (decoded['targets'] as List?)?.cast<String>() ?? const <String>[];
        final validConfigurations = rawConfigurations
            .where(isValidIosBuildOption)
            .toList();
        final validTargets = rawTargets.where(isValidIosBuildOption).toList();
        _iosBuildOptionsCache[cacheKey] = (
          configurations: validConfigurations.toSet(),
          targets: validTargets.toSet(),
        );
        sanitizedOutput =
            validConfigurations.length == rawConfigurations.length &&
                validTargets.length == rawTargets.length
            ? jsonOutput
            : jsonEncode(<String, Object?>{
                ...decoded,
                'configurations': validConfigurations,
                'targets': validTargets,
              });
      } on Object catch (e) {
        return <String, String?>{
          kErrorField: 'Failed to parse iOS build options: $e',
        };
      }
      return await _handleJsonOutput(sanitizedOutput);
    } on Object catch (e) {
      return _handleRunFlutterError(e);
    }
  }

  /// Retrieves iOS universal link settings for [configuration] and [target] in
  /// the Flutter project at [rootPath].
  Future<Map<String, Object?>> getIosUniversalLinkSettings({
    required String rootPath,
    required String configuration,
    required String target,
    String? ide,
    bool suppressAnalytics = false,
  }) async {
    final (:resolvedPath, :error) = validateRootPath(rootPath);
    if (resolvedPath == null) {
      return <String, String?>{kErrorField: error};
    }
    if (!isValidIosBuildOption(configuration) ||
        !isValidIosBuildOption(target)) {
      return <String, String?>{
        kErrorField:
            'Invalid iOS build configuration ($configuration) or target ($target) for "$rootPath". '
            '$_fileIssueMessage',
      };
    }
    final cacheKey = path.canonicalize(resolvedPath);
    final validOptions = _iosBuildOptionsCache[cacheKey];
    if (validOptions == null) {
      return <String, String?>{
        kErrorField:
            'iOS build options for "$rootPath" have not been parsed yet. '
            '$_fileIssueMessage',
      };
    }
    if (!validOptions.configurations.contains(configuration) ||
        !validOptions.targets.contains(target)) {
      return <String, String?>{
        kErrorField:
            'Unknown iOS build configuration ($configuration) or target ($target) for "$rootPath". '
            '$_fileIssueMessage',
      };
    }
    try {
      final outputFilePath = await _runFlutterCommand(
        <String>[
          'analyze',
          '--ios',
          '--output-universal-link-settings',
          '--configuration=$configuration',
          '--target=$target',
        ],
        workingDirectory: resolvedPath,
        outputMatcher: _outputFilePathRegex,
        ide: ide,
        suppressAnalytics: suppressAnalytics,
      );
      return await _handleReadJsonFile(
        outputFilePath,
        resolvedRootPath: resolvedPath,
      );
    } on Object catch (e) {
      return _handleRunFlutterError(e);
    }
  }
}

/// Error thrown when invoking or parsing output from a Flutter CLI command.
class _FlutterProcessError extends Error {
  _FlutterProcessError(this.message);

  /// The error message.
  final String message;

  @override
  String toString() => 'Error: $message';
}
