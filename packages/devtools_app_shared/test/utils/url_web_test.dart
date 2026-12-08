// Copyright 2026 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

@TestOn('browser')
library;

import 'package:devtools_app_shared/src/utils/url/_url_web.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart';

void main() {
  group('url web utilities', () {
    late String originalUrl;

    setUp(() {
      originalUrl = window.location.toString();
    });

    tearDown(() {
      window.history.replaceState(window.history.state, '', originalUrl);
    });

    test(
      'updateQueryParameter adds, updates, and removes query parameters',
      () {
        updateQueryParameter('ext_test_key', 'value1');
        expect(loadQueryParams()['ext_test_key'], 'value1');

        updateQueryParameter('ext_test_key', 'value2');
        expect(loadQueryParams()['ext_test_key'], 'value2');

        updateQueryParameter('ext_test_key', null);
        expect(loadQueryParams().containsKey('ext_test_key'), isFalse);
      },
    );

    test('tryReplaceHistoryState succeeds for same-origin URL', () {
      final targetUri = Uri.parse(
        originalUrl,
      ).replace(queryParameters: {'ext_replace_test': '1'});

      expect(tryReplaceHistoryState(targetUri.toString()), isTrue);
      expect(loadQueryParams()['ext_replace_test'], '1');
    });

    test('tryReplaceHistoryState catches real browser SecurityError on '
        'cross-origin URL', () {
      expect(
        tryReplaceHistoryState('https://cross-origin.example.com/blocked'),
        isFalse,
      );
      expect(window.location.toString(), originalUrl);
    });

    test(
      'tryReplaceHistoryState skips replaceState when origin is opaque or empty',
      () {
        var replaceStateCalled = false;

        expect(
          tryReplaceHistoryState(
            originalUrl,
            origin: 'null',
            replaceState: (_) => replaceStateCalled = true,
          ),
          isFalse,
        );
        expect(replaceStateCalled, isFalse);

        expect(
          tryReplaceHistoryState(
            originalUrl,
            origin: '',
            replaceState: (_) => replaceStateCalled = true,
          ),
          isFalse,
        );
        expect(replaceStateCalled, isFalse);
      },
    );

    test('tryReplaceHistoryState catches SecurityError DOMException from '
        'replaceState', () {
      expect(
        tryReplaceHistoryState(
          originalUrl,
          origin: 'http://localhost:9100',
          replaceState: (_) => throw DOMException(
            'Blocked in sandboxed origin',
            'SecurityError',
          ),
        ),
        isFalse,
      );
    });

    test('tryReplaceHistoryState rethrows non-SecurityError exceptions', () {
      expect(
        () => tryReplaceHistoryState(
          originalUrl,
          origin: 'http://localhost:9100',
          replaceState: (_) => throw StateError('unexpected failure'),
        ),
        throwsStateError,
      );
    });
  });
}
