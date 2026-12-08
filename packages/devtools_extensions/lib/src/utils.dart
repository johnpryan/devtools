// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

import 'dart:js_interop';

import 'package:devtools_app_shared/web_utils.dart';
import 'package:devtools_shared/devtools_shared.dart';
import 'package:web/web.dart';

import 'api/model.dart';

/// The serialized opaque origin returned by browsers (for example, inside a
/// sandboxed iframe without `allow-same-origin`).
const opaqueOrigin = 'null';

Uri? _tryParseCanonicalHttpOrigin(String origin) {
  if (origin.isEmpty || origin == opaqueOrigin) return null;

  final uri = Uri.tryParse(origin);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }

  try {
    if (uri.origin != origin) return null;
  } on StateError {
    return null;
  }

  return uri;
}

/// Extracts and validates the canonical HTTP(S) origin from a full [url],
/// returning `null` for non-HTTP(S) URLs, URLs with userinfo, or malformed URLs.
Uri? _tryParseHttpOriginFromUrl(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.userInfo.isNotEmpty) {
    return null;
  }

  try {
    return _tryParseCanonicalHttpOrigin(uri.origin);
  } on StateError {
    return null;
  }
}

/// Returns whether [origin] is a canonical, non-opaque HTTP(S) origin.
bool isCanonicalHttpOrigin(String origin) =>
    _tryParseCanonicalHttpOrigin(origin) != null;

/// Returns whether [origin] is an allowed DevTools host origin for receiving
/// `postMessage` events in a DevTools extension.
///
/// Requires [origin] to be a canonical HTTP(S) origin (rejecting empty, opaque
/// `'null'`, non-HTTP(S), and malformed origins).
///
/// The extension's effective origin is derived from [windowOrigin], or, when
/// [windowOrigin] is opaque (`'null'`) and [windowLocation] is provided (for
/// example, in a sandboxed iframe without `allow-same-origin`), from the
/// HTTP(S) origin of [windowLocation].
///
/// Accepts [origin] when it equals the effective extension origin, or when both
/// [origin] and the effective extension origin are loopback HTTP(S) origins
/// (such as `http://localhost:<port>` and `http://127.0.0.1:<port>` during
/// local development with `dt run`, or when extensions are served on a separate
/// loopback origin).
bool isAllowedDevToolsOrigin(
  String origin, {
  required String windowOrigin,
  String? windowLocation,
}) {
  final originUri = _tryParseCanonicalHttpOrigin(origin);
  if (originUri == null) return false;

  final effectiveWindowOriginUri =
      _tryParseCanonicalHttpOrigin(windowOrigin) ??
      (windowOrigin == opaqueOrigin && windowLocation != null
          ? _tryParseHttpOriginFromUrl(windowLocation)
          : null);
  if (effectiveWindowOriginUri == null) return false;

  if (origin == effectiveWindowOriginUri.origin) return true;

  return isLoopbackHost(effectiveWindowOriginUri.host) &&
      isLoopbackHost(originUri.host);
}

DevToolsExtensionEvent? tryParseExtensionEvent(Event e) {
  if (e.isMessageEvent) {
    final messageData = (e as MessageEvent).data.dartify();
    if (messageData != null) {
      return DevToolsExtensionEvent.tryParse(messageData);
    }
  }
  return null;
}
