// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/desktop_profile_admission_provider.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_fields.dart';
import '../domain/desktop_viewer.dart';
import '../../../l10n/app_localizations.dart';

/// A local, ephemeral renderer with only two bounded bridge messages.
class DesktopWebView extends ConsumerStatefulWidget {
  const DesktopWebView({
    required this.viewer,
    required this.control,
    this.assetBundle,
    super.key,
  });
  final DesktopViewer viewer;
  final bool control;
  @visibleForTesting
  final AssetBundle? assetBundle;
  @override
  ConsumerState<DesktopWebView> createState() => DesktopWebViewState();
}

/// One native renderer. Its key changes on every admitted stream.
class DesktopWebViewState extends ConsumerState<DesktopWebView> {
  late final Object _generation;
  bool get _current =>
      mounted && identical(_generation, widget.viewer.surfaceGeneration);
  @override
  void initState() {
    super.initState();
    _generation = widget.viewer.surfaceGeneration;
    // Plugin diagnostics include raw console and bridge payloads. Disable them
    // before any platform view exists, including in debug builds on iOS/macOS.
    PlatformInAppWebViewController.debugLoggingSettings.enabled = false;
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationOk,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token('bridge_privacy'),
        'pluginDebugLogging': LogValue.flag(false),
      },
    );
  }

  InAppWebViewController? _controller;
  bool _ready = false, _bridgeBusy = false;
  Timer? _startup;
  final Set<String> _moduleUrls = {};
  Future<bool> _localDocument() async {
    final controller = _controller;
    if (controller == null) return false;
    final url = await bounded(
      controller.getUrl(),
      within: const Duration(seconds: 6),
      onTimeout: LogEvents.agentDesktopOperationTimedOut,
    );
    return _current && url?.toString() == 'https://desktop.invalid/';
  }

  late final Future<String> _html = _loadHtml();
  Future<String> _loadHtml() async {
    await ref.read(desktopProfileAdmissionProvider)();
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token('render_bundle')},
    );
    final html = await bounded(
      (widget.assetBundle ?? rootBundle).loadString(
        'assets/agent_code/desktop_viewer.html',
      ),
      within: const Duration(seconds: 6),
      onTimeout: LogEvents.agentDesktopOperationTimedOut,
    );
    if (html.length > 2097152) throw StateError('desktop_bridge_limit');
    final importMap = RegExp(
      r'type="importmap">(.*?)</script>',
      dotAll: true,
    ).firstMatch(html)?.group(1);
    if (importMap == null) throw StateError('desktop_renderer_failed');
    final imports = (jsonDecode(importMap) as Map)['imports'] as Map;
    _moduleUrls.addAll(imports.values.cast<String>());
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationOk,
      releaseVisible: true,
      fields: {'operation': LogValue.token('render_bundle')},
    );
    return html;
  }

  void _fail(Object error) {
    _startup?.cancel();
    if (_current) {
      widget.viewer.renderFailed(error);
    } else {
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationDegraded,
        releaseVisible: true,
        error: error,
        fields: {
          'operation': LogValue.token('render_retired'),
          'errorCode': LogValue.errorCode(AppErrorCode.desktopProtocolRejected),
        },
      );
    }
  }

  Future<Object?> _rfb(List<dynamic> args) async {
    if (!_current ||
        !_ready ||
        _bridgeBusy ||
        args.length != 1 ||
        args[0] is! String ||
        (args[0] as String).length > 87384) {
      _fail(StateError('desktop_bridge_shape'));
      return false;
    }
    _bridgeBusy = true;
    try {
      if (!await _localDocument() || !_current) {
        throw StateError('desktop_bridge_origin');
      }
      final bytes = base64Decode(args[0] as String);
      if (bytes.length > 65536) throw StateError('desktop_bridge_limit');
      await widget.viewer.send(bytes);
      return _current &&
          (widget.viewer.state == DesktopViewerState.watch ||
              widget.viewer.state == DesktopViewerState.control);
      // log-hygiene: ignore _fail calls renderFailed, which emits agent.desktop_operation.failed/timed_out.
    } catch (error) {
      _fail(error);
      return false;
    } finally {
      _bridgeBusy = false;
    }
  }

  Future<void> showKeyboard() async {
    if (!_current || !_ready || !widget.control) {
      _fail(StateError('desktop_renderer_retired'));
      return;
    }
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token('keyboard')},
    );
    try {
      final label = AppLocalizations.of(context)!.desktopTakeoverKeyboard;
      final accepted = await bounded(
        _controller!.evaluateJavascript(
          source: 'window.desktopKeyboard(${jsonEncode(label)})',
        ),
        within: const Duration(seconds: 6),
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
      );
      if (!_current || accepted != true) {
        throw StateError('desktop_renderer_rejected');
      }
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationOk,
        releaseVisible: true,
        fields: {'operation': LogValue.token('keyboard')},
      );
      // log-hygiene: ignore _fail calls renderFailed, emitting agent.desktop_operation.failed/timed_out.
    } catch (error) {
      _fail(error);
    }
  }

  Future<void> _paint(Uint8List bytes) async {
    if (!_current || !_ready) throw StateError('desktop_renderer_retired');
    final accepted = await _controller!.evaluateJavascript(
      source: 'window.desktopReceive(${jsonEncode(base64Encode(bytes))})',
    );
    if (accepted != true) throw StateError('desktop_renderer_rejected');
  }

  Future<void> _status(List<dynamic> args) async {
    if (!_current) {
      _fail(StateError('desktop_renderer_retired'));
      return;
    }
    if (args.length != 1 || args[0] != 'ready' || _ready) {
      _fail(StateError('desktop_renderer_failed'));
      return;
    }
    _ready = true;
    _startup?.cancel();
    try {
      if (!await _localDocument()) throw StateError('desktop_bridge_origin');
      final started = await bounded(
        _controller!.evaluateJavascript(
          source: 'window.desktopStart(${widget.control})',
        ),
        within: const Duration(seconds: 6),
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
      );
      if (!_current || started != true) {
        throw StateError('desktop_renderer_start');
      }
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationOk,
        releaseVisible: true,
        fields: {'operation': LogValue.token('render_start')},
      );
      await widget.viewer.receive(_paint);
      // log-hygiene: ignore _fail calls renderFailed, which emits agent.desktop_operation.failed/timed_out.
    } catch (error) {
      _fail(error);
    }
  }

  @override
  void dispose() {
    _ready = false;
    _startup?.cancel();
    // The platform view is destroyed, never kept alive or cached. Dart has
    // already retired keys and queues before this subtree is removed.
    final controller = _controller;
    if (controller != null) {
      runDetachedAction(
        event: LogEvents.agentDesktopOperationFailed,
        fields: {
          'operation': LogValue.token('render_clear'),
          'errorCode': LogValue.errorCode(AppErrorCode.desktopOperationFailed),
        },
        action: () async {
          await controller.evaluateJavascript(
            source: 'window.desktopClear?.()',
          );
        },
      );
    }
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!desktopViewerAvailableOn(defaultTargetPlatform)) {
      AppLogger.instance.event(
        LogEvents.agentDesktopAdmissionBlocked,
        releaseVisible: true,
        fields: {
          'platform': LogValue.name(defaultTargetPlatform),
          'viewerAvailable': LogValue.flag(false),
          'errorCode': LogValue.errorCode(AppErrorCode.desktopAdmissionBlocked),
          'failureCategory': LogValue.errorType(
            UnsupportedError('viewer_unavailable'),
          ),
        },
      );
      return const SizedBox.expand();
    }
    return FutureBuilder<String>(
      future: _html,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          final error = snapshot.error!;
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentDesktopOperationTimedOut
                : LogEvents.agentDesktopOperationFailed,
            error: error,
            fields: {
              'operation': LogValue.token('render_bundle'),
              'failureCategory': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(
                error is TimeoutException
                    ? AppErrorCode.desktopOperationTimedOut
                    : AppErrorCode.desktopOperationFailed,
              ),
            },
          );
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _fail(snapshot.error!),
          );
          return const SizedBox.expand();
        }
        if (!snapshot.hasData) return const SizedBox.expand();
        return InAppWebView(
          initialData: InAppWebViewInitialData(
            data: snapshot.data!,
            baseUrl: WebUri('https://desktop.invalid/'),
          ),
          initialSettings: InAppWebViewSettings(
            // Android incognito clears the process-wide cookie jar, including
            // other app browsers. This local origin cannot access their cookies.
            incognito: defaultTargetPlatform != TargetPlatform.android,
            databaseEnabled: false,
            domStorageEnabled: false,
            useOnRenderProcessGone: true,
            geolocationEnabled: false,
            cacheEnabled: false,
            saveFormData: false,
            isInspectable: false,
            disableContextMenu: true,
            javaScriptCanOpenWindowsAutomatically: false,
            supportMultipleWindows: false,
            allowFileAccess: false,
            allowContentAccess: false,
            allowFileAccessFromFileURLs: false,
            allowUniversalAccessFromFileURLs: false,
            useShouldOverrideUrlLoading: true,
            useShouldInterceptRequest: true,
          ),
          onWebViewCreated: (controller) {
            _controller = controller;
            _startup = Timer(
              const Duration(seconds: 6),
              () => _fail(TimeoutException('desktop_renderer_start')),
            );
            controller.addJavaScriptHandler(
              handlerName: 'desktopRfb',
              callback: _rfb,
            );
            controller.addJavaScriptHandler(
              handlerName: 'desktopStatus',
              callback: _status,
            );
          },
          shouldOverrideUrlLoading: (_, _) async =>
              NavigationActionPolicy.CANCEL,
          shouldInterceptRequest: (_, request) async {
            if (_moduleUrls.contains(request.url.toString())) return null;
            return WebResourceResponse(
              data: Uint8List(0),
              statusCode: 403,
              reasonPhrase: 'Blocked',
            );
          },
          onConsoleMessage: (_, message) {
            // Native admission sends fixed codes only. Never forward page console
            // text: it can contain keystrokes or pixels, even in debug builds.
            final reason = switch (message.message) {
              'unbound_bridge_blocked:bridge_argument_limit' =>
                'bridge_argument_limit',
              'unbound_bridge_blocked:bridge_pending_limit' =>
                'bridge_pending_limit',
              'unbound_bridge_blocked:bridge_invalid_call' =>
                'bridge_invalid_call',
              'unbound_bridge_blocked:bridge_queue_unavailable' =>
                'bridge_queue_unavailable',
              _ => null,
            };
            if (reason == null) return;
            AppLogger.instance.event(
              LogEvents.agentDesktopOperationFailed,
              releaseVisible: true,
              error: StateError('bridge_rejected'),
              fields: {
                'operation': LogValue.token('native_bridge'),
                'reason': LogValue.token(reason),
                'errorCode': LogValue.errorCode(
                  AppErrorCode.desktopProtocolRejected,
                ),
              },
            );
            _fail(StateError('desktop_bridge_rejected'));
          },
          onCreateWindow: (_, _) async => false,
          onPermissionRequest: (_, request) async => PermissionResponse(
            resources: request.resources,
            action: PermissionResponseAction.DENY,
          ),
          onReceivedError: (_, _, _) =>
              _fail(StateError('desktop_webview_load')),
          onRenderProcessGone: (_, _) async {
            _fail(StateError('desktop_webview_gone'));
          },
        );
      },
    );
  }
}
