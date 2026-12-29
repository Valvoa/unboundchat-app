import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../core/async/bounded.dart';
import '../../../features/agent/domain/agent_browser_tab.dart';
import '../../logging/log_events.dart';
import 'browser_tab_controller.dart';
import 'agent_browser_session_service.dart' show BrowserUrlPolicy;

/// Parent policy copied into a child while it is still unable to load.
class WebViewChildSetup {
  WebViewChildSetup({
    required this.contentWorld,
    required InAppWebViewSettings settings,
    required Iterable<UserScript> scripts,
    required this.navigationBlockError,
    required this.shouldBlockResource,
    this.environment,
  }) : scripts = List.unmodifiable(scripts),
       _settings = settings.copy();

  final ContentWorld contentWorld;
  final InAppWebViewSettings _settings;

  /// Includes the parent's content rules, cookie mode and intercept settings.
  InAppWebViewSettings get settings => _settings.copy();
  final WebViewEnvironment? environment;
  final List<UserScript> scripts;
  final Future<String?> Function(Uri, {required bool isMainFrame})
  navigationBlockError;
  final Future<bool> Function(Uri) shouldBlockResource;
}

/// Engine seam: preparation MUST keep native transport/loads suspended until
/// scripts, isolated-world binding and URL/resource guards are installed.
abstract interface class WebViewPopupHost<T extends Object> {
  /// Creates an app handle synchronously, without starting native work.
  /// Its close callback must join any later preparation before releasing it.
  T createPausedChild({int? windowId});
  Future<void> prepareChild(T child, WebViewChildSetup setup, {int? windowId});
  Future<void> adoptChild(T child, int windowId);
  Future<void> loadChild(T child, Uri url);
}

/// Installed plugin evidence. Native adoption exists on all four platforms;
/// none alone proves that our private-world/guard setup precedes first load.
class WebViewPopupSupport {
  const WebViewPopupSupport(
    this.package,
    this.nativeAdoption,
    this.nativeChildSetupBeforeFirstLoad,
    this.setupLimit,
  );
  final String package;
  final bool nativeAdoption;

  /// Every currently audited plugin lacks at least one required native-child
  /// ownership/setup guarantee. A new plugin version needs a fresh audit.
  final bool nativeChildSetupBeforeFirstLoad;

  /// Audited setup/ownership limit; technical metadata, never a page message.
  final String setupLimit;

  static WebViewPopupSupport installed(TargetPlatform platform) =>
      switch (platform) {
        TargetPlatform.android => const WebViewPopupSupport(
          'flutter_inappwebview_android-1.1.3',
          true,
          false,
          'transport_before_scripts',
        ),
        TargetPlatform.windows => const WebViewPopupSupport(
          'flutter_inappwebview_windows-0.6.0',
          true,
          false,
          'setup_not_awaited',
        ),
        TargetPlatform.iOS => const WebViewPopupSupport(
          'flutter_inappwebview_ios-1.1.2',
          true,
          false,
          'shared_configuration_and_page_window_id',
        ),
        TargetPlatform.macOS => const WebViewPopupSupport(
          'flutter_inappwebview_macos-1.1.2',
          true,
          false,
          'shared_configuration_and_page_window_id',
        ),
        _ => const WebViewPopupSupport(
          'unavailable',
          false,
          false,
          'native_adoption_unavailable',
        ),
      };
}

// Source audit (installed pub cache; read-only):
// Android FlutterWebView.java:101-124 sends transport before posted scripts;
// InAppWebView.java:265 skips initial scripts on a document-start popup.
// Windows in_app_webview_manager.cpp:165-170 assigns NewWindow/ends deferral;
// InAppWebView::prepare queues Fetch/script setup without awaiting completion.
// Apple children share the parent's WKWebViewConfiguration. iOS
// InAppWebView.swift:542-547 and macOS:189-194 skip child script preparation,
// so parent private-world scripts/content rules apply before first load, and
// URL checks defer until adoption. Separate child scripts cannot be installed;
// bridge routing trusts page-supplied _windowId (iOS:2827, macOS equivalent).
// Those ownership limits still require childSetupUnavailable.

/// Retains a real child and opener; never reconstructs a popup request as GET.
class WebViewPopupAdapter<T extends Object> {
  WebViewPopupAdapter({
    required this.tabs,
    required this.host,
    required this.platform,
    required this.setup,
    this.operationWithin = const Duration(seconds: 30),
  });

  final BrowserTabController<T> tabs;
  final WebViewPopupHost<T> host;
  final TargetPlatform platform;
  final WebViewChildSetup setup;
  final Duration operationWithin;

  Future<AgentBrowserTab> openNative({
    required int windowId,
    required String openerId,
  }) async {
    if (!WebViewPopupSupport.installed(platform).nativeAdoption) {
      throw const BrowserTabException(BrowserTabFault.nativeChildUnsupported);
    }
    if (!WebViewPopupSupport.installed(
      platform,
    ).nativeChildSetupBeforeFirstLoad) {
      throw const BrowserTabException(BrowserTabFault.childSetupUnavailable);
    }
    if (windowId < 0) throw ArgumentError.value(windowId);
    tabs.pageFor(openerId);
    return _open(windowId: windowId, openerId: openerId);
  }

  /// Tool-created views begin blank; first navigation is separately guarded.
  Future<AgentBrowserTab> openOwned(Uri url, {bool activate = true}) async {
    final checked = BrowserUrlPolicy.validate(url.toString());
    if (!checked.allowed ||
        await bounded(
              setup.navigationBlockError(
                checked.navigationUri!,
                isMainFrame: true,
              ),
              within: operationWithin,
              onTimeout: LogEvents.agentBrowserStartupTimedOut,
            ) !=
            null) {
      throw const BrowserTabException(BrowserTabFault.blockedUrl);
    }
    final tab = await _open(url: checked.navigationUri!);
    return activate ? tabs.switchTo(tab.id) : tab;
  }

  Future<AgentBrowserTab> _open({
    int? windowId,
    String? openerId,
    Uri? url,
  }) async {
    tabs.requireCapacity();
    final page = host.createPausedChild(windowId: windowId);
    final tab = tabs.admit(page, openerId: openerId, activate: false);
    try {
      await bounded(
        host.prepareChild(page, setup, windowId: windowId),
        within: operationWithin,
        onTimeout: LogEvents.agentBrowserStartupTimedOut,
      );
      tabs.pageFor(tab.id);
      if (windowId != null) {
        await bounded(
          host.adoptChild(page, windowId),
          within: operationWithin,
          onTimeout: LogEvents.agentBrowserStartupTimedOut,
        );
      } else {
        await bounded(
          host.loadChild(page, url!),
          within: operationWithin,
          onTimeout: LogEvents.agentBrowserStartupTimedOut,
        );
      }
      tabs.pageFor(tab.id);
      return tabs.list().singleWhere((entry) => entry.id == tab.id);
    } on Object catch (error) {
      if (tabs.ownsTab(tab.id)) {
        try {
          await tabs.close(tab.id);
        } on Object catch (cleanupError) {
          throw WebViewPopupSetupException(error, cleanupError);
        }
      }
      rethrow;
    }
  }
}

/// Both the initial setup failure and retained cleanup debt stay visible.
class WebViewPopupSetupException implements Exception {
  const WebViewPopupSetupException(this.setupFailure, this.cleanupFailure);
  final Object setupFailure;
  final Object cleanupFailure;
}
