// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

class _NativeEngine extends Fake
    implements
        BrowserSessionEngine,
        BrowserLiveSessionEngine,
        BrowserLiveNavigationEngine {
  final closed = <String>[];
  final navigationEvents = StreamController<BrowserLiveNavigation>.broadcast(
    sync: true,
  );

  @override
  Stream<BrowserLiveNavigation> get liveNavigations => navigationEvents.stream;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async => BrowserNavigationResult.completed(
    session: BrowserSession.create(
      id: sessionId,
      runId: runId,
      currentUrl: url,
    ),
  );

  @override
  Widget buildLiveView(String sessionId) =>
      const Focus(autofocus: true, child: SizedBox.expand());

  @override
  Future<Uint8List?> captureLiveThumbnail(
    String sessionId, {
    bool force = false,
  }) async => null;

  @override
  Future<void> closeSession(String sessionId) async => closed.add(sessionId);
}

void main() {
  for (final input in ['tap', 'scroll', 'wheel', 'key']) {
    testWidgets('native takeover $input refreshes the idle clock', (
      tester,
    ) async {
      var now = DateTime.utc(2026);
      final engine = _NativeEngine();
      addTearDown(engine.navigationEvents.close);
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
      );
      addTearDown(browser.dispose);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'login');
      await browser.closeRunSessionsBounded(1);
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: browser.buildLiveView(first.sessionId)!,
        ),
      );
      now = now.add(const Duration(minutes: 9));
      switch (input) {
        case 'tap':
          await tester.tapAt(const Offset(20, 20));
        case 'scroll':
          await tester.dragFrom(const Offset(20, 200), const Offset(0, -100));
        case 'wheel':
          await tester.sendEventToBinding(
            const PointerScrollEvent(
              position: Offset(20, 20),
              scrollDelta: Offset(0, 100),
            ),
          );
        case 'key':
          await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      }
      now = now.add(const Duration(minutes: 9));
      await browser.openUrl(runId: 2, url: 'https://example.org');
      expect(engine.closed, isNot(contains(first.sessionId)));
      now = now.add(const Duration(minutes: 1));
      await browser.openUrl(runId: 3, url: 'https://example.org');
      expect(engine.closed, contains(first.sessionId));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  test(
    'passive browser navigation cannot renew an attached takeover',
    () async {
      var now = DateTime.utc(2026);
      final engine = _NativeEngine();
      addTearDown(engine.navigationEvents.close);
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
      );
      addTearDown(browser.dispose);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'login');
      final listener = browser.watchLive(first.sessionId).listen((_) {});
      addTearDown(listener.cancel);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(minutes: 59));
      engine.navigationEvents.add(
        BrowserLiveNavigation(
          sessionId: first.sessionId,
          url: Uri.parse('https://example.com/automatic-refresh'),
          title: 'Automatic refresh',
          canGoBack: false,
          canGoForward: false,
        ),
      );
      expect(browser.liveStateFor(1)?.url?.path, '/automatic-refresh');
      now = now.add(const Duration(minutes: 1));
      await browser.openUrl(runId: 2, url: 'https://example.org');
      expect(engine.closed, contains(first.sessionId));
    },
  );
}
