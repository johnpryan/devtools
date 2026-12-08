// Copyright 2020 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

// ignore_for_file: unused-code, this file is exported via config specific exports.

import 'package:logging/logging.dart';
import 'package:meta/meta.dart';
import 'package:web/web.dart';

const _opaqueOrigin = 'null';

final _log = Logger('devtools_app_shared/url');

Map<String, String> loadQueryParams({String Function(String)? urlModifier}) {
  var url = getWebUrl()!;
  url = urlModifier?.call(url) ?? url;
  return Uri.parse(url).queryParameters;
}

String? getWebUrl() => window.location.toString();

void webRedirect(String url) {
  window.location.replace(url);
}

void webReload() {
  window.location.reload();
}

/// Updates the query parameter with [key] to the new [value], and optionally
/// reloads the page when [reload] is true.
///
/// If the document is running in an opaque origin (for example, inside a
/// sandboxed iframe without `allow-same-origin`) or `history.replaceState`
/// throws a `SecurityError`, the history update is skipped rather than
/// throwing an uncaught exception.
void updateQueryParameter(String key, String? value, {bool reload = false}) {
  final newQueryParams = Map.of(loadQueryParams());
  if (value == null) {
    newQueryParams.remove(key);
  } else {
    newQueryParams[key] = value;
  }
  final newUri = Uri.parse(
    window.location.toString(),
  ).replace(queryParameters: newQueryParams);
  tryReplaceHistoryState(newUri.toString());

  if (reload) {
    window.location.reload();
  }
}

/// Attempts to replace the current browser history entry URL with [url].
///
/// Returns `true` if `history.replaceState` succeeded, or `false` if the
/// document origin is opaque (`'null'` or empty) or `history.replaceState`
/// threw a `SecurityError`.
@visibleForTesting
bool tryReplaceHistoryState(
  String url, {
  String? origin,
  void Function(String url)? replaceState,
}) {
  final effectiveOrigin = origin ?? window.origin;
  if (effectiveOrigin.isEmpty || effectiveOrigin == _opaqueOrigin) {
    _log.fine(
      'Skipping history.replaceState because the document origin is opaque '
      '("$effectiveOrigin").',
    );
    return false;
  }

  try {
    if (replaceState != null) {
      replaceState(url);
    } else {
      window.history.replaceState(window.history.state, '', url);
    }
    return true;
  } catch (e) {
    if (_isSecurityError(e)) {
      _log.fine('Skipping history.replaceState due to SecurityError: $e');
      return false;
    }
    rethrow;
  }
}

/// Returns whether [error] represents a browser `SecurityError` `DOMException`.
bool _isSecurityError(Object error) {
  return error.toString().contains('SecurityError');
}
