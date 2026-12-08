// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:io';

import 'package:collection/collection.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

import '../utils/file_utils.dart';
import 'constants.dart';
import 'extension_model.dart';
import 'yaml_utils.dart';

/// Manages the `devtools_options.yaml` file and allows read / write access.
class DevToolsOptions {
  static const _extensionsKey = 'extensions';
  static const _descriptionKey = 'description';
  static const _documentationKey = 'documentation';
  static const _defaultOptions =
      '''
$_descriptionKey: This file stores settings for Dart & Flutter DevTools.
$_documentationKey: https://docs.flutter.dev/tools/devtools/extensions#configure-extension-enablement-states
$_extensionsKey:
''';

  /// Resolves symbolic links on the parent directory of [optionsUri] to return
  /// the canonical absolute file path to `devtools_options.yaml`.
  ///
  /// Returns `null` if [optionsUri] is not a valid local `file://` URI named
  /// `devtools_options.yaml`, if its parent directory does not exist, or if the
  /// target `devtools_options.yaml` entry is a symbolic link or non-regular
  /// file (such as a directory).
  static String? resolveOptionsFilePath(Uri optionsUri) {
    if (!isValidLocalFileUri(optionsUri)) return null;

    final filePath = p.normalize(optionsUri.toFilePath());
    if (p.basename(filePath) != devtoolsOptionsFileName) return null;

    final parentDir = Directory(p.dirname(filePath));
    if (!parentDir.existsSync()) return null;

    try {
      final resolvedParent = p.normalize(parentDir.resolveSymbolicLinksSync());
      final resolvedFilePath = p.join(resolvedParent, devtoolsOptionsFileName);
      if (FileSystemEntity.isLinkSync(resolvedFilePath)) return null;
      final entityType = FileSystemEntity.typeSync(
        resolvedFilePath,
        followLinks: false,
      );
      if (entityType != FileSystemEntityType.notFound &&
          entityType != FileSystemEntityType.file) {
        return null;
      }
      if (entityType == FileSystemEntityType.file) {
        final canonicalFilePath = p.normalize(
          File(resolvedFilePath).resolveSymbolicLinksSync(),
        );
        if (!p.equals(canonicalFilePath, resolvedFilePath)) {
          return null;
        }
      }
      return resolvedFilePath;
    } on FileSystemException {
      return null;
    }
  }

  /// Returns the current enabled state of [packageName] (falls back to
  /// [extensionName]) in the 'devtools_options.yaml' file at
  /// [devtoolsOptionsUri].
  ///
  /// When [createIfAbsent] is `true` (the default) and the
  /// 'devtools_options.yaml' file does not exist, it will be created with an
  /// empty set of extensions. When [createIfAbsent] is `false`,
  /// [ExtensionEnabledState.none] is returned without creating the file on
  /// disk.
  ///
  /// Returns [ExtensionEnabledState.error] if [devtoolsOptionsUri] is invalid,
  /// points to a symbolic link, or the file cannot be read or parsed as valid
  /// DevTools options YAML.
  ///
  /// [devtoolsOptionsUri] is expected to be a local `file://` URI named
  /// `devtools_options.yaml`.
  ExtensionEnabledState lookupExtensionEnabledState({
    required Uri devtoolsOptionsUri,
    required String extensionName,
    String? packageName,
    bool createIfAbsent = true,
  }) {
    final options = _optionsAsMap(
      optionsUri: devtoolsOptionsUri,
      createIfAbsent: createIfAbsent,
    );
    if (options == null) return ExtensionEnabledState.error;

    final extensions = _parseExtensionsList(options);
    if (extensions == null) return ExtensionEnabledState.error;

    final targetKey = _targetKey(
      extensionName: extensionName,
      packageName: packageName,
    );
    for (final e in extensions) {
      if (e.keys.first == targetKey) {
        return _extensionStateForValue(e[targetKey]);
      }
    }
    return ExtensionEnabledState.none;
  }

  /// Sets the enabled state of [packageName] (falls back to [extensionName])
  /// in the 'devtools_options.yaml' file at [devtoolsOptionsUri].
  ///
  /// If the 'devtools_options.yaml' file does not exist, it will be created.
  ///
  /// Returns [ExtensionEnabledState.error] if [devtoolsOptionsUri] is invalid,
  /// points to a symbolic link, or the file cannot be read, parsed, or written.
  ///
  /// [devtoolsOptionsUri] is expected to be a local `file://` URI named
  /// `devtools_options.yaml`.
  ExtensionEnabledState setExtensionEnabledState({
    required Uri devtoolsOptionsUri,
    required String extensionName,
    String? packageName,
    required bool enable,
  }) {
    final options = _optionsAsMap(optionsUri: devtoolsOptionsUri);
    if (options == null) return ExtensionEnabledState.error;

    final extensions = _parseExtensionsList(options);
    if (extensions == null) return ExtensionEnabledState.error;
    options[_extensionsKey] = extensions;

    final targetKey = _targetKey(
      extensionName: extensionName,
      packageName: packageName,
    );

    // Write the new enabled state to the map.
    final extension = extensions.firstWhereOrNull(
      (e) => e.keys.first == targetKey,
    );
    if (extension == null) {
      extensions.add({targetKey: enable});
    } else {
      extension[targetKey] = enable;
    }

    if (!_writeToOptionsFile(
      optionsUri: devtoolsOptionsUri,
      options: options,
    )) {
      return ExtensionEnabledState.error;
    }

    // Lookup the enabled state from the file we just wrote to to ensure that
    // we are not returning an out of sync result.
    return lookupExtensionEnabledState(
      devtoolsOptionsUri: devtoolsOptionsUri,
      extensionName: extensionName,
      packageName: packageName,
      createIfAbsent: false,
    );
  }

  /// Returns the map key used to store enablement state in
  /// `devtools_options.yaml`, preferring a non-empty [packageName] over
  /// [extensionName].
  String _targetKey({
    required String extensionName,
    required String? packageName,
  }) {
    return (packageName != null && packageName.isNotEmpty)
        ? packageName
        : extensionName;
  }

  /// Extracts and validates the `extensions` list from [options].
  ///
  /// Returns an empty list if the `extensions` key is absent or `null`, or
  /// `null` if the value is malformed (not a list of single-key maps).
  List<Map<String, Object?>>? _parseExtensionsList(
    Map<String, Object?> options,
  ) {
    final rawExtensions = options[_extensionsKey];
    if (rawExtensions == null) return <Map<String, Object?>>[];
    if (rawExtensions is! List) return null;

    final parsed = <Map<String, Object?>>[];
    for (final entry in rawExtensions) {
      if (entry is! Map<String, Object?> || entry.length != 1) {
        return null;
      }
      parsed.add(entry);
    }
    return parsed;
  }

  /// Returns the content of the `devtools_options.yaml` file at [optionsUri]
  /// as a Map, or `null` if [optionsUri] is invalid or the file cannot be read
  /// or parsed as a YAML map.
  ///
  /// When [createIfAbsent] is `false` and the file does not exist on disk,
  /// returns an empty map without creating the file.
  Map<String, Object?>? _optionsAsMap({
    required Uri optionsUri,
    bool createIfAbsent = true,
  }) {
    final optionsFile = _lookupOptionsFile(
      optionsUri,
      createIfAbsent: createIfAbsent,
    );
    if (optionsFile == null) return null;
    if (!optionsFile.existsSync()) {
      // Only reachable when [createIfAbsent] is false.
      return <String, Object?>{};
    }
    try {
      final parsed = loadYaml(optionsFile.readAsStringSync());
      if (parsed is! YamlMap) return null;
      return parsed.toDartMap();
    } on FormatException {
      // Catches [YamlException] and malformed UTF-8/YAML format errors.
      return null;
    } on FileSystemException {
      return null;
    }
  }

  /// Writes the `devtools_options.yaml` file at [optionsUri] with the value of
  /// [options] as YAML.
  ///
  /// Any existing content in `devtools_options.yaml` will be overwritten.
  /// Returns `true` if the write succeeded, or `false` if the file could not
  /// be validated or written.
  bool _writeToOptionsFile({
    required Uri optionsUri,
    required Map<String, Object?> options,
  }) {
    final optionsFile = _lookupOptionsFile(optionsUri);
    if (optionsFile == null) return false;
    try {
      final yamlEditor = YamlEditor('');
      yamlEditor.update([], options);
      optionsFile.writeAsStringSync(yamlEditor.toString(), flush: true);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  /// Returns the `devtools_options.yaml` file at [optionsUri], or `null` if
  /// [optionsUri] fails [resolveOptionsFilePath] validation or cannot be
  /// created.
  ///
  /// If [createIfAbsent] is `true` and `devtools_options.yaml` does not already
  /// exist, it will be created and written with [_defaultOptions], and then
  /// returned. If [createIfAbsent] is `false` and the file does not exist, the
  /// non-existent [File] handle is returned without creating the file on disk.
  File? _lookupOptionsFile(Uri optionsUri, {bool createIfAbsent = true}) {
    final resolvedPath = resolveOptionsFilePath(optionsUri);
    if (resolvedPath == null) return null;

    final optionsFile = File(resolvedPath);
    if (!optionsFile.existsSync() && createIfAbsent) {
      try {
        optionsFile
          ..createSync()
          ..writeAsStringSync(_defaultOptions, flush: true);
      } on FileSystemException {
        return null;
      }
    }
    return optionsFile;
  }

  /// Converts a raw YAML enablement value into an [ExtensionEnabledState].
  ExtensionEnabledState _extensionStateForValue(Object? value) {
    switch (value) {
      case true:
        return ExtensionEnabledState.enabled;
      case false:
        return ExtensionEnabledState.disabled;
      default:
        return ExtensionEnabledState.none;
    }
  }
}
