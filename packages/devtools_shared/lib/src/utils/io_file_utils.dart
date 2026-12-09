// Copyright 2026 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:io';

import 'package:path/path.dart' as p;

import 'file_utils.dart';

/// File name of a Dart or Flutter package manifest.
const _pubspecYamlFileName = 'pubspec.yaml';

/// Name of the Dart tooling metadata directory in a package root.
const _dartToolDirName = '.dart_tool';

/// File name of the package configuration file inside [_dartToolDirName].
const _packageConfigJsonFileName = 'package_config.json';

/// Environment variables holding the user's home directory on POSIX (`HOME`)
/// and Windows (`USERPROFILE`).
const _homeEnvVarKeys = ['HOME', 'USERPROFILE'];

/// Returns whether [filePath] is a non-empty local absolute path without null
/// bytes, UNC/device prefixes, or Windows drive-relative forms, and converts to
/// a valid local `file://` URI via [isValidLocalFileUri].
bool isValidLocalAbsolutePath(String filePath) {
  if (filePath.isEmpty ||
      filePath.contains('\x00') ||
      _isUncOrDevicePath(filePath) ||
      !p.isAbsolute(filePath) ||
      (Platform.isWindows && p.rootPrefix(filePath).length < 3)) {
    return false;
  }
  try {
    return isValidLocalFileUri(Uri.file(filePath));
  } on ArgumentError {
    return false;
  }
}

/// Validates that [dirPath] is an existing local absolute directory path
/// containing a Dart or Flutter package marker, and is not a UNC/device path,
/// the filesystem root, or the user's home directory (or an ancestor of it).
///
/// By default, requires a `pubspec.yaml` file in the symlink-resolved
/// directory. When [allowPackageConfigOnly] is `true`, a
/// `.dart_tool/package_config.json` file is also accepted.
///
/// Returns the normalized symlink-resolved directory path if valid, or a
/// descriptive error reason if [dirPath] must be rejected.
({String? resolvedPath, String? error}) validateLocalPackageDirectory(
  String dirPath, {
  bool allowPackageConfigOnly = false,
  Map<String, String>? environment,
}) {
  if (!isValidLocalAbsolutePath(dirPath)) {
    return (
      resolvedPath: null,
      error: 'must be a non-empty absolute local directory path.',
    );
  }

  final dir = Directory(p.normalize(dirPath));
  if (!dir.existsSync()) {
    return (resolvedPath: null, error: 'directory does not exist.');
  }

  final String resolvedDirPath;
  try {
    resolvedDirPath = p.normalize(dir.resolveSymbolicLinksSync());
  } on FileSystemException catch (e) {
    return (
      resolvedPath: null,
      error: 'failed to resolve symbolic links ($e).',
    );
  }

  if (!isValidLocalAbsolutePath(resolvedDirPath)) {
    return (resolvedPath: null, error: invalidLocalFileUriMessage);
  }

  if (p.equals(resolvedDirPath, p.rootPrefix(resolvedDirPath))) {
    return (resolvedPath: null, error: 'cannot be the filesystem root.');
  }

  if (_isUserHomeOrAncestorDirectory(
    resolvedDirPath,
    environment: environment ?? Platform.environment,
  )) {
    return (
      resolvedPath: null,
      error: 'cannot be the user home directory or an ancestor of it.',
    );
  }

  final hasPubspec = File(
    p.join(resolvedDirPath, _pubspecYamlFileName),
  ).existsSync();
  final hasPackageConfig =
      allowPackageConfigOnly &&
      File(
        p.join(resolvedDirPath, _dartToolDirName, _packageConfigJsonFileName),
      ).existsSync();
  if (!hasPubspec && !hasPackageConfig) {
    return (
      resolvedPath: null,
      error: allowPackageConfigOnly
          ? 'directory does not contain $_pubspecYamlFileName or '
                '$_dartToolDirName/$_packageConfigJsonFileName.'
          : 'directory does not contain $_pubspecYamlFileName.',
    );
  }

  return (resolvedPath: resolvedDirPath, error: null);
}

/// Returns whether [filePath] begins with two path separators (such as a
/// Windows UNC path `\\server\share`, `//server/share`, or device path
/// `\\?\...`).
bool _isUncOrDevicePath(String filePath) {
  if (filePath.length < 2) return false;
  final first = filePath[0];
  final second = filePath[1];
  return (first == '/' || first == r'\') && (second == '/' || second == r'\');
}

/// Returns whether [resolvedDirPath] matches or is an ancestor of the current
/// user's home directory from `HOME` or `USERPROFILE`.
bool _isUserHomeOrAncestorDirectory(
  String resolvedDirPath, {
  required Map<String, String> environment,
}) {
  for (final envKey in _homeEnvVarKeys) {
    final homePath = _getEnvCaseInsensitive(environment, envKey);
    if (homePath == null || homePath.isEmpty) continue;
    final normalizedHome = p.normalize(homePath);
    String resolvedHome;
    try {
      resolvedHome = p.normalize(
        Directory(normalizedHome).resolveSymbolicLinksSync(),
      );
    } on FileSystemException {
      resolvedHome = normalizedHome;
    }
    if (p.equals(resolvedDirPath, resolvedHome) ||
        p.isWithin(resolvedDirPath, resolvedHome)) {
      return true;
    }
  }
  return false;
}

/// Looks up [key] in [environment] case-insensitively.
String? _getEnvCaseInsensitive(Map<String, String> environment, String key) {
  final direct = environment[key];
  if (direct != null) return direct;
  final lowerKey = key.toLowerCase();
  for (final MapEntry(key: envKey, value: envValue) in environment.entries) {
    if (envKey.toLowerCase() == lowerKey) return envValue;
  }
  return null;
}
