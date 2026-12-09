// Copyright 2026 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:io';

import 'package:path/path.dart' as path;

/// Resolved command details for invoking the Flutter CLI.
typedef FlutterCommand = ({
  String executable,
  List<String> arguments,
  Map<String, String> extraEnvironment,
});

/// Resolves the Flutter SDK root directory from [environment] (`FLUTTER_ROOT`),
/// [resolvedExecutable], or absolute `PATH` entries on Windows.
///
/// Returns `null` if the Flutter SDK root cannot be determined.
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

  // Attempt to find the Flutter root from the Dart executable path.
  final executable = resolvedExecutable ?? Platform.resolvedExecutable;
  final dartPathSegments = pathContext.split(executable);
  final flutterFolderSegmentIndex = dartPathSegments.lastIndexWhere(
    (segment) => pathContext.equals(segment, 'flutter'),
  );
  if (flutterFolderSegmentIndex != -1 &&
      flutterFolderSegmentIndex + 1 < dartPathSegments.length &&
      pathContext.equals(
        dartPathSegments[flutterFolderSegmentIndex + 1],
        'bin',
      )) {
    return pathContext.joinAll(
      dartPathSegments.sublist(0, flutterFolderSegmentIndex + 1),
    );
  }

  // Also detect a Flutter SDK root with a custom folder name when running from
  // `<flutterRoot>/bin/cache/dart-sdk/bin/dart(.exe)`.
  const embeddedDartSuffixLength = 5;
  if (dartPathSegments.length > embeddedDartSuffixLength) {
    final suffixStart = dartPathSegments.length - embeddedDartSuffixLength;
    final expectedSuffix = pathContext.join(
      'bin',
      'cache',
      'dart-sdk',
      'bin',
      windows ? 'dart.exe' : 'dart',
    );
    if (pathContext.equals(
      pathContext.joinAll(dartPathSegments.sublist(suffixStart)),
      expectedSuffix,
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
  // SDK. Relative, drive-relative, and UNC PATH entries are skipped to avoid
  // CWD or remote lookup.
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
        if (!pathContext.equals(pathContext.basename(normalizedEntry), 'bin')) {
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

/// Builds the executable, arguments, and additional environment variables to
/// invoke Flutter with [flutterArguments].
///
/// On Windows, when a Flutter SDK root is known and the Dart executable,
/// `flutter_tools.snapshot`, and `flutter_tools` `package_config.json` all
/// exist, this invokes `dart.exe` directly instead of `flutter.bat` to avoid
/// `cmd.exe` command-line parsing and working-directory binary lookup.
FlutterCommand buildFlutterCommand(
  List<String> flutterArguments, {
  Map<String, String>? environment,
  String? resolvedExecutable,
  bool? isWindows,
  bool Function(String filePath)? fileExists,
}) {
  final windows = isWindows ?? Platform.isWindows;
  final pathContext = windows ? path.windows : path.posix;
  final exists = fileExists ?? (String filePath) => File(filePath).existsSync();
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

/// Returns whether [filePath] begins with two path separators (such as a
/// Windows UNC path `\\server\share`, `//server/share`, or device path
/// `\\?\...`).
bool _isUncOrDevicePath(String filePath) =>
    filePath.length >= 2 &&
    (filePath[0] == '/' || filePath[0] == r'\') &&
    (filePath[1] == '/' || filePath[1] == r'\');

/// Looks up [key] in [environment] case-insensitively.
String? _getEnvCaseInsensitive(Map<String, String> environment, String key) {
  final lowerKey = key.toLowerCase();
  for (final MapEntry(key: envKey, value: envValue) in environment.entries) {
    if (envKey.toLowerCase() == lowerKey) return envValue;
  }
  return null;
}
