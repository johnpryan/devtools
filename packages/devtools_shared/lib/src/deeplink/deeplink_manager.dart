// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:convert';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as path;
import 'package:unified_analytics/unified_analytics.dart';

import '../utils/file_utils.dart';
import 'xcode_build_options.dart';

/// Resolved command details for invoking the Flutter CLI.
@visibleForTesting
typedef FlutterCommand = ({
  String executable,
  List<String> arguments,
  Map<String, String> extraEnvironment,
});

/// Manages invoking Flutter CLI deep link analysis commands for Android and iOS
/// projects.
class DeeplinkManager {
  /// File name of a Dart or Flutter package manifest.
  static const _pubspecYamlFileName = 'pubspec.yaml';

  /// Environment variables holding the user's home directory on POSIX (`HOME`)
  /// and Windows (`USERPROFILE`).
  static const _homeEnvVarKeys = ['HOME', 'USERPROFILE'];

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
  static final _iosBuildOptionsCache = <String, XcodeBuildOptions>{};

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
  static bool isValidAndroidBuildVariant(String value) {
    if (value.isEmpty ||
        value.startsWith('-') ||
        value == '.' ||
        value.contains('..')) {
      return false;
    }
    return _androidBuildVariantAllowlistRegex.hasMatch(value);
  }

  /// Returns whether [value] is a valid iOS Xcode configuration or target name.
  ///
  /// Rejects empty values, leading or trailing whitespace, leading `-`, path
  /// traversal sequences (`..` or `.`), and any character outside
  /// `[A-Za-z0-9._ -]`.
  @visibleForTesting
  static bool isValidIosBuildOption(String value) {
    if (value.isEmpty ||
        value.trim() != value ||
        value.startsWith('-') ||
        value == '.' ||
        value.contains('..')) {
      return false;
    }
    return _iosBuildOptionAllowlistRegex.hasMatch(value);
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
    if (rootPath.isEmpty ||
        rootPath.contains('\x00') ||
        _isUncOrDevicePath(rootPath) ||
        !path.isAbsolute(rootPath) ||
        (Platform.isWindows && path.rootPrefix(rootPath).length < 3)) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": must be a non-empty '
            'absolute local directory path.',
      );
    }

    if (!_isValidLocalPathUri(rootPath)) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": '
            '$invalidLocalFileUriMessage',
      );
    }

    final dir = Directory(path.normalize(rootPath));
    if (!dir.existsSync()) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": directory does not exist.',
      );
    }

    final String resolvedDirPath;
    try {
      resolvedDirPath = path.normalize(dir.resolveSymbolicLinksSync());
    } on FileSystemException catch (e) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": failed to resolve symbolic '
            'links ($e).',
      );
    }

    if (_isUncOrDevicePath(resolvedDirPath) ||
        !path.isAbsolute(resolvedDirPath) ||
        !_isValidLocalPathUri(resolvedDirPath)) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": '
            '$invalidLocalFileUriMessage',
      );
    }

    if (path.equals(resolvedDirPath, path.rootPrefix(resolvedDirPath))) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": cannot be the filesystem '
            'root.',
      );
    }

    if (_isUserHomeOrAncestorDirectory(
      resolvedDirPath,
      environment: environment ?? Platform.environment,
    )) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": cannot be the user home '
            'directory or an ancestor of it.',
      );
    }

    final hasPubspec = File(
      path.join(resolvedDirPath, _pubspecYamlFileName),
    ).existsSync();
    if (!hasPubspec) {
      return (
        resolvedPath: null,
        error:
            'Invalid project root path "$rootPath": directory does not contain '
            '$_pubspecYamlFileName.',
      );
    }

    return (resolvedPath: resolvedDirPath, error: null);
  }

  /// Returns whether [filePath] begins with two path separators (such as a
  /// Windows UNC path `\\server\share`, `//server/share`, or device path
  /// `\\?\...`).
  static bool _isUncOrDevicePath(String filePath) {
    if (filePath.length < 2) return false;
    final first = filePath[0];
    final second = filePath[1];
    return (first == '/' || first == r'\') && (second == '/' || second == r'\');
  }

  /// Returns whether [filePath] converts to a valid local `file://` URI.
  static bool _isValidLocalPathUri(String filePath) {
    try {
      return isValidLocalFileUri(Uri.file(filePath));
    } on ArgumentError {
      return false;
    }
  }

  /// Returns whether [resolvedDirPath] matches or is an ancestor of the
  /// current user's home directory from `HOME` or `USERPROFILE`.
  static bool _isUserHomeOrAncestorDirectory(
    String resolvedDirPath, {
    required Map<String, String> environment,
  }) {
    for (final envKey in _homeEnvVarKeys) {
      final homePath = _getEnvCaseInsensitive(environment, envKey);
      if (homePath == null || homePath.isEmpty) continue;
      final normalizedHome = path.normalize(homePath);
      String resolvedHome;
      try {
        resolvedHome = path.normalize(
          Directory(normalizedHome).resolveSymbolicLinksSync(),
        );
      } on FileSystemException {
        resolvedHome = normalizedHome;
      }
      if (path.equals(resolvedDirPath, resolvedHome) ||
          path.isWithin(resolvedDirPath, resolvedHome)) {
        return true;
      }
    }
    return false;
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

  /// Runs [executable] with [arguments] in [workingDirectory] using an
  /// environment built via [buildEnvironment].
  @visibleForTesting
  Future<ProcessResult> runProcess(
    String executable, {
    required List<String> arguments,
    required String workingDirectory,
    required String? ide,
    required bool suppressAnalytics,
    Map<String, String>? extraEnvironment,
  }) {
    return Process.run(
      executable,
      arguments,
      workingDirectory: workingDirectory,
      environment: buildEnvironment(
        ide: ide,
        suppressAnalytics: suppressAnalytics,
        extraEnvironment: extraEnvironment,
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
  ///
  /// Optional [extraEnvironment] entries (such as `FLUTTER_ROOT`) are merged
  /// before applying IDE and analytics overrides.
  // TODO(https://github.com/dart-lang/tools/issues/2803): Pass the IDE as a
  // `fallbackRootTool` to `getEnvironment()` once it supports one.
  @visibleForTesting
  Map<String, String> buildEnvironment({
    required String? ide,
    required bool suppressAnalytics,
    Map<String, String>? extraEnvironment,
  }) {
    final ideTool = ide == null ? null : _ideToDashTool[ide.toLowerCase()];
    return {
      ...getEnvironment(
        currentTool: DashTool.devtools,
        suppressAnalytics: suppressAnalytics,
      ),
      ...?extraEnvironment,
      if (ideTool != null) DashEnvVar.tool.name: ideTool.label,
      if (suppressAnalytics) DashEnvVar.suppressAnalytics.name: 'true',
    };
  }

  /// Resolves the Flutter SDK root directory from [environment] (`FLUTTER_ROOT`),
  /// [resolvedExecutable], or absolute `PATH` entries on Windows.
  ///
  /// Returns `null` if the Flutter SDK root cannot be determined.
  @visibleForTesting
  String? resolveFlutterRoot({
    Map<String, String>? environment,
    String? resolvedExecutable,
    bool? isWindows,
    bool Function(String filePath)? fileExists,
  }) {
    final env = environment ?? Platform.environment;
    final windows = isWindows ?? Platform.isWindows;
    final pathContext = windows ? path.windows : path.posix;

    final envFlutterRoot = windows
        ? _getEnvCaseInsensitive(env, 'FLUTTER_ROOT')
        : env['FLUTTER_ROOT'];
    if (envFlutterRoot != null && envFlutterRoot.isNotEmpty) {
      return envFlutterRoot;
    }

    // Attempt to find flutter root from dart binary path.
    final executable = resolvedExecutable ?? Platform.resolvedExecutable;
    final dartPathSegments = pathContext.split(executable);
    final flutterFolderSegmentIndex = _lastIndexOfSegment(
      dartPathSegments,
      'flutter',
      caseInsensitive: windows,
    );
    if (flutterFolderSegmentIndex != -1 &&
        flutterFolderSegmentIndex + 1 < dartPathSegments.length &&
        _segmentsEqual(
          dartPathSegments[flutterFolderSegmentIndex + 1],
          'bin',
          caseInsensitive: windows,
        )) {
      return pathContext.joinAll(
        dartPathSegments.sublist(0, flutterFolderSegmentIndex + 1),
      );
    }

    // Also detect a Flutter SDK root with a custom folder name when running
    // from `<flutterRoot>/bin/cache/dart-sdk/bin/dart(.exe)`.
    const embeddedDartSuffixLength = 5;
    if (dartPathSegments.length > embeddedDartSuffixLength) {
      final suffixStart = dartPathSegments.length - embeddedDartSuffixLength;
      final expectedDartBinary = windows ? 'dart.exe' : 'dart';
      if (_segmentsEqual(
            dartPathSegments[suffixStart],
            'bin',
            caseInsensitive: windows,
          ) &&
          _segmentsEqual(
            dartPathSegments[suffixStart + 1],
            'cache',
            caseInsensitive: windows,
          ) &&
          _segmentsEqual(
            dartPathSegments[suffixStart + 2],
            'dart-sdk',
            caseInsensitive: windows,
          ) &&
          _segmentsEqual(
            dartPathSegments[suffixStart + 3],
            'bin',
            caseInsensitive: windows,
          ) &&
          _segmentsEqual(
            dartPathSegments[suffixStart + 4],
            expectedDartBinary,
            caseInsensitive: windows,
          )) {
        final candidateRoot = pathContext.joinAll(
          dartPathSegments.sublist(0, suffixStart),
        );
        if (!pathContext.equals(
          candidateRoot,
          pathContext.rootPrefix(candidateRoot),
        )) {
          return candidateRoot;
        }
      }
    }

    // On Windows, search absolute PATH entries for `flutter.bat` so direct
    // `dart.exe` + `flutter_tools.snapshot` invocation can still be used even
    // when `FLUTTER_ROOT` is unset and DevTools is running on a standalone Dart
    // SDK. Relative PATH entries are skipped to avoid CWD lookup.
    if (windows) {
      final exists =
          fileExists ?? (String filePath) => File(filePath).existsSync();
      final pathVar = _getEnvCaseInsensitive(env, 'PATH');
      if (pathVar != null && pathVar.isNotEmpty) {
        for (final rawEntry in pathVar.split(';')) {
          final entry = rawEntry.trim().replaceAll('"', '');
          if (entry.isEmpty ||
              _isUncOrDevicePath(entry) ||
              !pathContext.isAbsolute(entry) ||
              pathContext.rootPrefix(entry).length < 3) {
            continue;
          }
          final normalizedEntry = pathContext.normalize(entry);
          if (!_segmentsEqual(
            pathContext.basename(normalizedEntry),
            'bin',
            caseInsensitive: true,
          )) {
            continue;
          }
          final flutterBat = pathContext.join(normalizedEntry, 'flutter.bat');
          if (exists(flutterBat)) {
            final candidateRoot = pathContext.dirname(normalizedEntry);
            if (!pathContext.equals(
              candidateRoot,
              pathContext.rootPrefix(candidateRoot),
            )) {
              return candidateRoot;
            }
          }
        }
      }
    }

    return null;
  }

  /// Returns the path to the `flutter` executable (or `flutter.bat` on Windows).
  @visibleForTesting
  String getFlutterBinary({
    Map<String, String>? environment,
    String? resolvedExecutable,
    bool? isWindows,
  }) {
    final windows = isWindows ?? Platform.isWindows;
    final pathContext = windows ? path.windows : path.posix;
    final flutterRoot = resolveFlutterRoot(
      environment: environment,
      resolvedExecutable: resolvedExecutable,
      isWindows: windows,
    );
    if (flutterRoot == null) {
      // Fallback to use flutter from PATH.
      return windows ? 'flutter.bat' : 'flutter';
    }
    return pathContext.join(
      flutterRoot,
      'bin',
      windows ? 'flutter.bat' : 'flutter',
    );
  }

  /// Builds the executable, arguments, and additional environment variables to
  /// invoke Flutter with [flutterArguments].
  ///
  /// On Windows, when a Flutter SDK root is known and the Dart executable,
  /// `flutter_tools.snapshot`, and `flutter_tools` `package_config.json` all
  /// exist, this invokes `dart.exe` directly instead of `flutter.bat` to avoid
  /// `cmd.exe` command-line parsing and working-directory binary lookup.
  @visibleForTesting
  FlutterCommand buildFlutterCommand(
    List<String> flutterArguments, {
    Map<String, String>? environment,
    String? resolvedExecutable,
    bool? isWindows,
    bool Function(String filePath)? fileExists,
  }) {
    final windows = isWindows ?? Platform.isWindows;
    final pathContext = windows ? path.windows : path.posix;
    final exists =
        fileExists ?? (String filePath) => File(filePath).existsSync();
    final flutterRoot = resolveFlutterRoot(
      environment: environment,
      resolvedExecutable: resolvedExecutable,
      isWindows: windows,
      fileExists: exists,
    );

    if (windows && flutterRoot != null) {
      final dartExecutable = pathContext.join(
        flutterRoot,
        'bin',
        'cache',
        'dart-sdk',
        'bin',
        'dart.exe',
      );
      final packageConfig = pathContext.join(
        flutterRoot,
        'packages',
        'flutter_tools',
        '.dart_tool',
        'package_config.json',
      );
      final snapshot = pathContext.join(
        flutterRoot,
        'bin',
        'cache',
        'flutter_tools.snapshot',
      );
      if (exists(dartExecutable) && exists(packageConfig) && exists(snapshot)) {
        return (
          executable: dartExecutable,
          arguments: <String>[
            '--packages=$packageConfig',
            snapshot,
            ...flutterArguments,
          ],
          extraEnvironment: <String, String>{'FLUTTER_ROOT': flutterRoot},
        );
      }
    }

    final executable = flutterRoot == null
        ? (windows ? 'flutter.bat' : 'flutter')
        : pathContext.join(
            flutterRoot,
            'bin',
            windows ? 'flutter.bat' : 'flutter',
          );
    return (
      executable: executable,
      arguments: flutterArguments,
      extraEnvironment: const <String, String>{},
    );
  }

  /// Returns the last index of [target] in [segments], optionally comparing
  /// case-insensitively.
  static int _lastIndexOfSegment(
    List<String> segments,
    String target, {
    required bool caseInsensitive,
  }) {
    for (var i = segments.length - 1; i >= 0; i--) {
      if (_segmentsEqual(
        segments[i],
        target,
        caseInsensitive: caseInsensitive,
      )) {
        return i;
      }
    }
    return -1;
  }

  /// Compares two path segments for equality, optionally case-insensitively.
  static bool _segmentsEqual(
    String a,
    String b, {
    required bool caseInsensitive,
  }) {
    return caseInsensitive ? a.toLowerCase() == b.toLowerCase() : a == b;
  }

  /// Looks up [key] in [environment] case-insensitively.
  static String? _getEnvCaseInsensitive(
    Map<String, String> environment,
    String key,
  ) {
    final direct = environment[key];
    if (direct != null) return direct;
    final lowerKey = key.toLowerCase();
    for (final entry in environment.entries) {
      if (entry.key.toLowerCase() == lowerKey) {
        return entry.value;
      }
    }
    return null;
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
    final command = buildFlutterCommand(arguments);
    final result = await runProcess(
      command.executable,
      arguments: command.arguments,
      workingDirectory: workingDirectory,
      ide: ide,
      suppressAnalytics: suppressAnalytics,
      extraEnvironment: command.extraEnvironment.isEmpty
          ? null
          : command.extraEnvironment,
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
    if (filePath.isEmpty ||
        filePath.contains('\x00') ||
        _isUncOrDevicePath(filePath) ||
        !path.isAbsolute(filePath) ||
        (Platform.isWindows && path.rootPrefix(filePath).length < 3) ||
        !_isValidLocalPathUri(filePath)) {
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
        final rawOptions = XcodeBuildOptions.fromJson(jsonOutput);
        final validConfigurations = rawOptions.configurations
            .where(isValidIosBuildOption)
            .toList();
        final validTargets = rawOptions.targets
            .where(isValidIosBuildOption)
            .toList();
        final filteredMap = <String, Object?>{
          ...decoded,
          'configurations': validConfigurations,
          'targets': validTargets,
        };
        final filteredJson = jsonEncode(filteredMap);
        _iosBuildOptionsCache[cacheKey] = XcodeBuildOptions.fromJson(
          filteredJson,
        );
        sanitizedOutput =
            validConfigurations.length == rawOptions.configurations.length &&
                validTargets.length == rawOptions.targets.length
            ? jsonOutput
            : filteredJson;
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
