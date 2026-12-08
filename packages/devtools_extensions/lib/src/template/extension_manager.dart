// Copyright 2023 The Flutter Authors
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file or at https://developers.google.com/open-source/licenses/bsd.

part of 'devtools_extension.dart';

final _log = Logger('devtools_extensions/extension_manager');

const _vmServiceQueryParameter = 'uri';
const _dtdQueryParameter = 'dtdUri';

class ExtensionManager {
  ExtensionManager({
    @visibleForTesting bool? useSimulatedEnvironment,
    @visibleForTesting String? windowOrigin,
    @visibleForTesting String? windowLocation,
    @visibleForTesting
    void Function(Map<String, Object?> message, String targetOrigin)?
    postMessageCallback,
  }) : _isSimulatedEnvironment =
           useSimulatedEnvironment ?? _useSimulatedEnvironment,
       _windowOriginOverride = windowOrigin,
       _windowLocationOverride = windowLocation,
       _postMessageCallback = postMessageCallback;

  final bool _isSimulatedEnvironment;
  final String? _windowOriginOverride;
  final String? _windowLocationOverride;
  final void Function(Map<String, Object?> message, String targetOrigin)?
  _postMessageCallback;

  String get _windowOrigin => _windowOriginOverride ?? window.origin;

  String get _windowLocation => _windowLocationOverride ?? window.location.href;

  /// The verified origin of the parent DevTools host window, learned from the
  /// [DevToolsExtensionEventType.ping] handshake (or an earlier verified
  /// DevTools event).
  ///
  /// Used as the default `targetOrigin` in [postMessageToDevTools] so that
  /// extensions running on a different origin (for example, a separate loopback
  /// port or a sandboxed opaque origin) post messages back to the verified
  /// DevTools host rather than [Window.origin].
  @visibleForTesting
  String? get verifiedDevToolsOrigin => _verifiedDevToolsOrigin;
  String? _verifiedDevToolsOrigin;

  /// Whether an initial [DevToolsExtensionEventType.vmServiceConnection]
  /// request from [_init] still needs to be sent once the parent DevTools
  /// origin is learned via [DevToolsExtensionEventType.ping].
  bool _pendingVmServiceConnectionRequest = false;

  /// The `targetOrigin` to which [_init] already sent an initial
  /// [DevToolsExtensionEventType.vmServiceConnection] request, if any.
  ///
  /// When [DevToolsExtensionEventType.ping] arrives from a different origin
  /// (for example, when DevTools and the extension are served on separate
  /// loopback ports), the initial request posted to [Window.origin] would not
  /// have been delivered, so it is resent to the verified parent origin.
  String? _initialVmServiceRequestOrigin;

  final _registeredEventHandlers =
      <DevToolsExtensionEventType, ExtensionEventHandler>{};

  /// Whether dark theme is enabled for DevTools.
  ///
  /// The DevTools extension will rebuild with the appropriate theme on
  /// notifications from this notifier.
  final darkThemeEnabled = ValueNotifier<bool>(useDarkThemeAsDefault);

  /// Registers an event handler for [DevToolsExtensionEvent]s of type [type].
  ///
  /// When an event of type [type] is received by the extension, [handler] will
  /// be called after any default event handling takes place for event [type].
  /// See [_handleExtensionEvent].
  void registerEventHandler(
    DevToolsExtensionEventType type,
    ExtensionEventHandler handler,
  ) {
    _registeredEventHandlers[type] = handler;
  }

  /// Unregisters an event handler for [DevToolsExtensionEvent]s of type [type]
  /// that was originally registered by calling [registerEventHandler].
  void unregisterEventHandler(DevToolsExtensionEventType type) {
    _registeredEventHandlers.remove(type);
  }

  /// The listener that is added to the extension iFrame to receive messages
  /// from DevTools.
  ///
  /// We need to store this in a variable so that the listener is properly
  /// removed in [_dispose].
  EventListener? _handleMessageListener;

  Future<void> _init() async {
    window.addEventListener(
      'message',
      _handleMessageListener = handleMessage.toJS,
    );

    // TODO(kenz): handle the ide theme that may be part of the query params.
    final queryParams = loadQueryParams();
    final themeValue = queryParams[ExtensionEventParameters.theme];
    _setThemeForValue(themeValue);

    final dtdUri = queryParams[_dtdQueryParameter];
    if (dtdUri != null) {
      await _connectToDtd(dtdUri);
    }

    final vmServiceUri = queryParams[_vmServiceQueryParameter];
    if (vmServiceUri == null && !_isSimulatedEnvironment) {
      // Request the vm service uri for the connected app. DevTools will
      // respond with a [DevToolsPluginEventType.connectedVmService] event
      // containing the currently connected app's vm service URI.
      requestVmServiceConnection();
    } else {
      unawaited(_connectToVmService(vmServiceUri));
    }
  }

  /// Requests the connected VM service URI from DevTools.
  ///
  /// If the parent DevTools origin is not yet verified (for example, when the
  /// extension is running in an opaque origin or on a different loopback port),
  /// the request is deferred or retried once the parent origin is learned via
  /// [DevToolsExtensionEventType.ping].
  @visibleForTesting
  void requestVmServiceConnection() {
    _pendingVmServiceConnectionRequest = true;
    final initialTargetOrigin = _resolveTargetOrigin(null);
    if (initialTargetOrigin != null &&
        _tryPostMessageToDevTools(
          DevToolsExtensionEvent(
            DevToolsExtensionEventType.vmServiceConnection,
          ),
          targetOrigin: initialTargetOrigin,
        )) {
      _initialVmServiceRequestOrigin = initialTargetOrigin;
    }
  }

  void _dispose() {
    _registeredEventHandlers.clear();
    _verifiedDevToolsOrigin = null;
    _pendingVmServiceConnectionRequest = false;
    _initialVmServiceRequestOrigin = null;
    window.removeEventListener('message', _handleMessageListener);
    _handleMessageListener = null;
  }

  @visibleForTesting
  void handleMessage(Event e) {
    if (!e.isMessageEvent) return;
    final event = e as MessageEvent;

    final expectedSource = _isSimulatedEnvironment ? window : window.parent;
    final source = event.source;
    if (expectedSource == null) return;
    if (source == null) {
      _log.warning(
        'Ignoring message event with null source (origin: ${event.origin}).',
      );
      return;
    }
    if (!source.strictEquals(expectedSource).toDart) {
      _log.fine(
        'Ignoring message event from unexpected source '
        '(origin: ${event.origin}).',
      );
      return;
    }

    final originAllowed =
        (!_isSimulatedEnvironment || event.origin == _windowOrigin) &&
        isAllowedDevToolsOrigin(
          event.origin,
          windowOrigin: _windowOrigin,
          windowLocation: _isSimulatedEnvironment ? null : _windowLocation,
        );
    if (!originAllowed) {
      _log.warning(
        'Ignoring message event from unexpected origin: ${event.origin}',
      );
      return;
    }

    final extensionEvent = tryParseExtensionEvent(event);
    if (extensionEvent != null) {
      _handleExtensionEvent(extensionEvent, event);
    }
  }

  void _handleExtensionEvent(
    DevToolsExtensionEvent extensionEvent,
    MessageEvent e,
  ) {
    // Ignore events that come from the [ExtensionManager] itself.
    if (extensionEvent.source == '$ExtensionManager') return;

    // Ignore events that are not supported for the DevTools => Extension
    // direction.
    if (!extensionEvent.type.supportedForDirection(
      ExtensionEventDirection.toExtension,
    )) {
      return;
    }

    switch (extensionEvent.type) {
      case DevToolsExtensionEventType.ping:
        _verifiedDevToolsOrigin = e.origin;
        postMessageToDevTools(
          DevToolsExtensionEvent(DevToolsExtensionEventType.pong),
          targetOrigin: e.origin,
        );
        if (_pendingVmServiceConnectionRequest) {
          _pendingVmServiceConnectionRequest = false;
          final previousOrigin = _initialVmServiceRequestOrigin;
          _initialVmServiceRequestOrigin = null;
          if (previousOrigin != e.origin) {
            postMessageToDevTools(
              DevToolsExtensionEvent(
                DevToolsExtensionEventType.vmServiceConnection,
              ),
            );
          }
        }
        break;
      case DevToolsExtensionEventType.vmServiceConnection:
        _verifiedDevToolsOrigin ??= e.origin;
        _pendingVmServiceConnectionRequest = false;
        _initialVmServiceRequestOrigin = null;
        final vmServiceUri =
            extensionEvent.data?[ExtensionEventParameters
                    .vmServiceConnectionUri]
                as String?;
        unawaited(_connectToVmService(vmServiceUri));
        break;
      case DevToolsExtensionEventType.themeUpdate:
        _verifiedDevToolsOrigin ??= e.origin;
        final value =
            extensionEvent.data?[ExtensionEventParameters.theme] as String?;
        _setThemeForValue(value);
        break;
      case DevToolsExtensionEventType.forceReload:
        _verifiedDevToolsOrigin ??= e.origin;
        window.location.reload();
      default:
        _log.warning(
          'Unrecognized event received by extension: '
          '(${extensionEvent.type} - ${e.data}',
        );
    }
    _registeredEventHandlers[extensionEvent.type]?.call(extensionEvent);
  }

  /// Posts a [DevToolsExtensionEvent] to the DevTools extension host.
  ///
  /// If [targetOrigin] is null, defaults to the verified parent DevTools origin
  /// learned during the [DevToolsExtensionEventType.ping] handshake, falling
  /// back to [Window.origin] only when the parent origin is not yet known and
  /// [Window.origin] is non-opaque.
  ///
  /// When [_useSimulatedEnvironment] is true, this message will be posted to
  /// the same [Window] that the extension is hosted in.
  void postMessageToDevTools(
    DevToolsExtensionEvent event, {
    String? targetOrigin,
  }) {
    _tryPostMessageToDevTools(event, targetOrigin: targetOrigin);
  }

  /// Attempts to post [event] to the DevTools host window, returning `true` if
  /// the message was posted and `false` if no valid target origin or target
  /// window was available.
  bool _tryPostMessageToDevTools(
    DevToolsExtensionEvent event, {
    String? targetOrigin,
  }) {
    final resolvedTargetOrigin = _resolveTargetOrigin(targetOrigin);
    if (resolvedTargetOrigin == null) {
      _log.warning(
        'Cannot post ${event.type} event to DevTools because the target '
        'origin is opaque or unknown.',
      );
      return false;
    }

    final message = <String, Object?>{
      ...event.toJson(),
      DevToolsExtensionEvent.sourceKey: '$ExtensionManager',
    };
    if (_postMessageCallback != null) {
      _postMessageCallback(message, resolvedTargetOrigin);
      return true;
    }

    final postWindow = _isSimulatedEnvironment ? window : window.parent;
    if (postWindow == null) return false;
    postWindow.postMessage(message.jsify(), resolvedTargetOrigin.toJS);
    return true;
  }

  /// Resolves the `targetOrigin` to pass to `postMessage`.
  ///
  /// Uses [explicitTargetOrigin] when provided (rejecting empty or opaque
  /// `'null'` values), otherwise uses [_verifiedDevToolsOrigin] learned from
  /// the DevTools host, falling back to [_windowOrigin] only when it is a
  /// canonical non-opaque HTTP(S) origin.
  String? _resolveTargetOrigin(String? explicitTargetOrigin) {
    if (explicitTargetOrigin != null) {
      if (explicitTargetOrigin.isEmpty ||
          explicitTargetOrigin == opaqueOrigin) {
        return null;
      }
      return explicitTargetOrigin;
    }
    if (_verifiedDevToolsOrigin != null) {
      return _verifiedDevToolsOrigin;
    }
    final currentOrigin = _windowOrigin;
    if (isCanonicalHttpOrigin(currentOrigin)) {
      return currentOrigin;
    }
    return null;
  }

  Future<void> _connectToVmService(String? vmServiceUri) async {
    // TODO(kenz): investigate. this is weird but `vmServiceUri` != null even
    // when the `toString()` representation is 'null'.
    if (vmServiceUri == null || vmServiceUri == 'null') {
      if (serviceManager.connectedState.value.connected) {
        await serviceManager.manuallyDisconnect();
      }
      if (loadQueryParams().containsKey(_vmServiceQueryParameter)) {
        updateQueryParameter(_vmServiceQueryParameter, null);
      }
      return;
    }

    try {
      final finishedCompleter = Completer<void>();
      final normalizedUri = normalizeVmServiceUri(vmServiceUri);
      if (normalizedUri == null) {
        throw Exception('unable to normalize uri because it is not absolute');
      }

      final vmService = await connect<VmService>(
        uri: normalizedUri,
        finishedCompleter: finishedCompleter,
        serviceFactory: VmService.defaultFactory,
      );
      await serviceManager.vmServiceOpened(
        vmService,
        onClosed: finishedCompleter.future,
      );
      updateQueryParameter(
        _vmServiceQueryParameter,
        serviceManager.serviceUri!,
      );
    } catch (e) {
      final errorMessage =
          'Unable to connect extension to VM service at $vmServiceUri: $e';
      showNotification('Error: $errorMessage');
      _log.shout(errorMessage);
    }
  }

  Future<void> _connectToDtd(String? dtdUri) async {
    // TODO(kenz): investigate. this is weird but `dtdUri` != null even
    // when the `toString()` representation is 'null'.
    if (dtdUri == null || dtdUri == 'null') {
      if (dtdManager.hasConnection) {
        await dtdManager.disconnect();
      }
      if (loadQueryParams().containsKey(_dtdQueryParameter)) {
        updateQueryParameter(_dtdQueryParameter, null);
      }
      return;
    }

    try {
      await dtdManager.connect(Uri.parse(dtdUri));
      updateQueryParameter(_dtdQueryParameter, dtdManager.uri.toString());
    } catch (e) {
      final errorMessage =
          'Unable to connect extension to the Dart Tooling Daemon at $dtdUri: $e';
      showNotification('Error: $errorMessage');
      _log.shout(errorMessage);
    }
  }

  void _setThemeForValue(String? themeValue) {
    final useDarkTheme =
        (themeValue == null && useDarkThemeAsDefault) ||
        themeValue == ExtensionEventParameters.themeValueDark;
    darkThemeEnabled.value = useDarkTheme;
    // Use a post frame callback so that we do not try to update this while a
    // build is in progress.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      updateQueryParameter(
        'theme',
        useDarkTheme
            ? ExtensionEventParameters.themeValueDark
            : ExtensionEventParameters.themeValueLight,
      );
    });
  }

  /// Show a notification in DevTools.
  ///
  /// This message will appear as a notification in the lower left corner of
  /// DevTools and will be automatically dismissed after a short time period
  /// (7 seconds).
  ///
  /// [message] the content of this notification.
  ///
  /// See also [ShowNotificationExtensionEvent].
  void showNotification(String message) {
    postMessageToDevTools(ShowNotificationExtensionEvent(message: message));
  }

  /// Show a banner message in DevTools.
  ///
  /// This message will float at the top of the DevTools on an extension's
  /// screen until the user dismisses it.
  ///
  /// [key] should be a unique identifier for this particular message. This is
  /// how DevTools will determine whether this message has already been shown.
  ///
  /// [type] should be one of 'warning' or 'error', which will determine the
  /// styling of the banner message.
  ///
  /// [message] the content of this banner message.
  ///
  /// [extensionName] must match the 'name' field in your DevTools extension's
  /// `config.yaml` file. This should also match the name of the extension's
  /// parent package.
  ///
  /// When [ignoreIfAlreadyDismissed] is true (the default case), this message
  /// can only be shown and dismissed once. Any subsequent call to show the
  /// same banner message will be ignored by DevTools. If you intend for a
  /// banner message to be shown more than once, set this value to true or
  /// consider using [showNotification] instead, which shows a notification in
  /// DevTools that automatically dismisses after a short time period.
  ///
  /// See also [ShowBannerMessageExtensionEvent].
  void showBannerMessage({
    required String key,
    required String type,
    required String message,
    required String extensionName,
    bool ignoreIfAlreadyDismissed = true,
  }) {
    postMessageToDevTools(
      ShowBannerMessageExtensionEvent(
        id: key,
        bannerMessageType: type,
        message: message,
        extensionName: extensionName,
        ignoreIfAlreadyDismissed: ignoreIfAlreadyDismissed,
      ),
    );
  }

  /// Copy [content] to clipboard from DevTools.
  ///
  /// [successMessage] is an optional message that DevTools will show as a
  /// notification when [content] has been successfully copied to the clipboard.
  /// Defaults to [CopyToClipboardExtensionEvent.defaultSuccessMessage].
  ///
  /// This method of copying text is preferred over calling `Clipboard.setData`
  /// directly because DevTools contains additional logic for copying text from
  /// within an IDE-embedded web view. This scenario will occur when a user is
  /// using a DevTools extension from within their IDE.
  void copyToClipboard(
    String content, {
    String successMessage = CopyToClipboardExtensionEvent.defaultSuccessMessage,
  }) {
    postMessageToDevTools(
      CopyToClipboardExtensionEvent(
        content: content,
        successMessage: successMessage,
      ),
    );
  }
}
