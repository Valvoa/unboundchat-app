// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../services/agent/browser/agent_browser_session_service.dart';
import '../../domain/agent_browser_live_state.dart';

/// How the live panel can show the agent's page on this device.
enum AgentBrowserLiveSurface {
  /// The running native WebView is embedded directly in the panel.
  nativeView,

  /// Bounded JPEG frames are shown and user input is forwarded (Linux).
  frameStream,
}

/// UI-facing operations for the agent browser: live view, takeover and the
/// signed-in sites of the private browser profile.
///
/// Presentation code talks to this interface instead of the browser session
/// service, so widget tests can substitute a fake live view.
abstract interface class AgentBrowserControls {
  /// Which live surface [sessionId] offers on this device.
  AgentBrowserLiveSurface surfaceFor(String sessionId);

  /// The page viewport in CSS pixels. Frame input is mapped into this space.
  Size get pageSize;

  /// The running page as a widget, or null when only frames are available.
  ///
  /// Build it once per panel: it attaches the headless WebView that the agent
  /// is already driving.
  Widget? buildLiveView(String sessionId);

  /// Pauses the agent and gives the user control of [sessionId].
  Future<void> takeControl(String sessionId);

  /// Returns control of [sessionId] to the agent.
  Future<void> giveBack(String sessionId);

  /// Back, forward, reload, or open [url] while the user is in control.
  /// Returns whether the navigation succeeded.
  Future<bool> navigate(
    String sessionId,
    AgentBrowserUserNavigation action, {
    String? url,
  });

  /// Current local dialog content, bound to a native page and dialog ID.
  AgentBrowserDialog? pendingDialog(String sessionId);

  /// Answers exactly [dialog]; false means its native authority has expired.
  Future<bool> answerDialog(
    AgentBrowserDialog dialog, {
    required bool accept,
    String? text,
  });

  /// Clicks [pagePoint] (CSS pixels) on a frame-stream page.
  Future<void> tap(String sessionId, Offset pagePoint);

  /// Scrolls a frame-stream page by [delta] CSS pixels.
  Future<void> scroll(String sessionId, Offset delta);

  /// Inserts [text] at the focused element of a frame-stream page.
  Future<void> typeText(String sessionId, String text);

  /// Presses one named key (for example `Enter`) on a frame-stream page.
  Future<void> pressKey(String sessionId, String key);

  /// Sites with sign-in cookies in the agent browser for this account.
  Future<List<String>> signedInSites();

  /// Signs the agent browser out of [domain].
  Future<void> forgetSite(String domain);

  /// Signs the agent browser out of every site and clears its data.
  Future<void> forgetAllSites();
}

/// The production [AgentBrowserControls], backed by the session service.
final agentBrowserControlsProvider = Provider<AgentBrowserControls>((ref) {
  return _ServiceAgentBrowserControls(
    ref.watch(agentBrowserSessionServiceProvider),
  );
});

/// Signed-in sites for the settings list. Invalidate after a forget.
final agentBrowserSignedInSitesProvider =
    FutureProvider.autoDispose<List<String>>(
      (ref) {
        return ref.watch(agentBrowserControlsProvider).signedInSites();
      },
      retry: (count, error) {
        // A failed privacy recovery must reach the existing unavailable state.
        // A new explicit read retries the latch; background retries hide refusal.
        if (error is BrowserSessionException &&
            error.errorType == 'browser_engine_unavailable') {
          return null;
        }
        return ProviderContainer.defaultRetry(count, error);
      },
    );

class _ServiceAgentBrowserControls implements AgentBrowserControls {
  _ServiceAgentBrowserControls(this._service);

  final AgentBrowserSessionService _service;

  @override
  AgentBrowserLiveSurface surfaceFor(String sessionId) =>
      _service.linuxController(sessionId) == null
      ? AgentBrowserLiveSurface.nativeView
      : AgentBrowserLiveSurface.frameStream;

  @override
  Size get pageSize => defaultTargetPlatform == TargetPlatform.android
      ? const Size(412, 915)
      : const Size(1280, 900);

  @override
  Widget? buildLiveView(String sessionId) => _service.buildLiveView(sessionId);

  @override
  Future<void> takeControl(String sessionId) =>
      _service.requestTakeover(sessionId, 'user');

  @override
  Future<void> giveBack(String sessionId) => _service.endTakeover(sessionId);

  @override
  Future<bool> navigate(
    String sessionId,
    AgentBrowserUserNavigation action, {
    String? url,
  }) async {
    final result = await _service.userNavigate(sessionId, action, url: url);
    return result.isSuccess;
  }

  @override
  AgentBrowserDialog? pendingDialog(String sessionId) =>
      _service.liveDialog(sessionId);

  @override
  Future<bool> answerDialog(
    AgentBrowserDialog dialog, {
    required bool accept,
    String? text,
  }) => _service.answerLiveDialog(dialog, accept: accept, text: text);

  @override
  Future<void> tap(String sessionId, Offset pagePoint) async {
    await _service
        .linuxController(sessionId)
        ?.userClick(pagePoint.dx, pagePoint.dy);
  }

  @override
  Future<void> scroll(String sessionId, Offset delta) async {
    await _service.linuxController(sessionId)?.userScroll(delta.dx, delta.dy);
  }

  @override
  Future<void> typeText(String sessionId, String text) async {
    await _service.linuxController(sessionId)?.userType(text);
  }

  @override
  Future<void> pressKey(String sessionId, String key) async {
    await _service.linuxController(sessionId)?.userKey(key);
  }

  @override
  Future<List<String>> signedInSites() => _service.listAgentBrowserSites();

  @override
  Future<void> forgetSite(String domain) =>
      _service.forgetAgentBrowserSite(domain);

  @override
  Future<void> forgetAllSites() => _service.forgetAgentBrowserData();
}
