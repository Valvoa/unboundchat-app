// SPDX-License-Identifier: MIT
// Native callback and group lifetime regressions from the phase B review.
import 'dart:io';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_tab.dart';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';

class _Controller extends Mock implements InAppWebViewController {}

class _Headless extends Mock implements HeadlessInAppWebView {}

NavigationAction _main(String url) => NavigationAction(
  request: URLRequest(url: WebUri(url)),
  isForMainFrame: true,
);

CreateWindowAction _applePopup(TargetPlatform platform, {bool link = true}) {
  // Apple 1.1.2 sends a null hasGesture and a native WKNavigationType value.
  debugDefaultTargetPlatformOverride = platform;
  try {
    return CreateWindowAction.fromMap({
      'request': {'url': 'https://popup.example/'},
      'windowId': 73,
      'isForMainFrame': true,
      'hasGesture': null,
      'navigationType': link ? 0 : -1,
    })!;
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // The plugin caches its enum's native values on their first use.
  _applePopup(TargetPlatform.iOS);
  setUpAll(
    () => registerFallbackValue(
      URLRequest(url: WebUri('https://fallback.example/')),
    ),
  );
  test(
    'W1 Windows: two quick popups, both plugin replays must be cancelled',
    () async {
      final parent = _Controller();
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(
        id: 'w',
        runId: 1,
        currentUrl: Uri.parse('https://parent.example/'),
      );
      engine.attachController(session, parent);
      await engine.nativePopupRequested(
        session.id,
        Uri.parse('https://a.example/pop'),
        windowId: 1,
      );
      await engine.nativePopupRequested(
        session.id,
        Uri.parse('https://b.example/pop'),
        windowId: 2,
      );
      // 0.6.0 defaultBehaviour replays each refused child in the parent, in order.
      final first = await engine.nativeNavigationOverrideRequested(
        session.id,
        _main('https://a.example/pop'),
      );
      final second = await engine.nativeNavigationOverrideRequested(
        session.id,
        _main('https://b.example/pop'),
      );
      expect(
        first,
        NavigationActionPolicy.CANCEL,
        reason: 'replay of popup A reaches the parent',
      );
      expect(second, NavigationActionPolicy.CANCEL);
    },
  );

  test('WebView popup limit is reported once', () async {
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
    );
    addTearDown(engine.dispose);
    final session = BrowserSession.create(id: 'receipt', runId: 1);
    engine.attachController(session, _Controller());
    await engine.nativePopupRequested(
      session.id,
      Uri.parse('https://popup.example/'),
    );
    expect(engine.tabMetadata(session.id)['popup_limit'], 'popup_unsupported');
    expect(engine.tabMetadata(session.id).containsKey('popup_limit'), isFalse);
  });
  test(
    'W2 Android: closing the first tab must not clear cookies or release the run lease',
    () async {
      final root = _Controller();
      final childController = _Controller();
      final childView = _Headless();
      when(() => childView.id).thenReturn('lease-child');
      when(() => childView.run()).thenAnswer((_) async {});
      when(() => childView.dispose()).thenAnswer((_) async {});
      when(() => childView.webViewController).thenReturn(childController);
      var cookieClears = 0;
      late InAppWebViewBrowserSessionEngine engine;
      engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        headlessViewFactory: () => childView,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        clearCookies: () async => cookieClears++,
        persistentSignIn: () async => false,
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(
        id: 'group',
        runId: 9,
        currentUrl: Uri.parse('https://parent.example/'),
      );
      engine.attachController(session, root);
      final before = await engine.tabs(session, action: 'list');
      when(
        () => childController.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {
        final id = engine.nativeSessionIds.last;
        engine.nativeNavigationStarted(id);
        engine.nativeNavigationCompleted(id);
      });
      await engine.tabs(
        session,
        action: 'open',
        url: Uri.parse('https://child.example/'),
      );
      final clearsBefore = cookieClears;
      await engine.tabs(
        session,
        action: 'close',
        tabId: before['active_tab_id'] as String,
      );
      expect(cookieClears, clearsBefore);
      expect(
        () => engine.attachController(
          BrowserSession.create(
            id: 'intruder',
            runId: 10,
            currentUrl: Uri.parse('https://x.example/'),
          ),
          _Controller(),
        ),
        throwsStateError,
        reason: 'the run admission slot must still be held by the group',
      );
    },
  );
  test(
    'Android owned child binds its world before its first load and can act',
    () async {
      const channel = MethodChannel('unboundchat/android_browser_actions');
      var bound = false;
      var acts = 0;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'bind') {
              bound = true;
              return true;
            }
            if (call.method == 'call') {
              final args = call.arguments as Map;
              if (args['method'] == 'act') {
                acts++;
                return jsonEncode({
                  'code': 'OK',
                  'beforeRev': 1,
                  'afterRev': 2,
                  'url': 'https://child.example/',
                  'navigated': false,
                  'changedRefs': <String>[],
                });
              }
              return true;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final child = _Controller();
      final view = _Headless();
      when(() => view.id).thenReturn('child-view');
      when(() => view.run()).thenAnswer((_) async {});
      when(() => view.dispose()).thenAnswer((_) async {});
      when(() => view.webViewController).thenReturn(child);
      when(
        () => child.getUrl(),
      ).thenAnswer((_) async => WebUri('https://child.example/'));
      final lookups = <String>[];
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.android,
        headlessViewFactory: () => view,
        hostLookup: (host) async {
          lookups.add(host);
          return [InternetAddress('93.184.216.34')];
        },
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(
        id: 'actions',
        runId: 1,
        currentUrl: Uri.parse('https://parent.example/'),
      );
      engine.attachController(session, _Controller());
      when(
        () => child.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {
        expect(bound, isTrue, reason: 'first load needs the private world');
        engine.nativeNavigationStarted(engine.nativeSessionIds.last);
        engine.nativeNavigationCompleted(engine.nativeSessionIds.last);
      });
      await engine.tabs(
        session,
        action: 'open',
        url: Uri.parse('https://child.example/'),
      );
      expect(
        lookups.toSet(),
        {'child.example'},
        reason: 'child setup checks its target, never a made-up parent URL',
      );
      expect(engine.pageActionsAvailable(session.id), isTrue);
      final outcome = await engine.act(
        session,
        BrowserActionRequest(
          doc: 'a' * 32,
          action: 'scroll',
          direction: 'down',
          amount: 50,
        ),
      );
      expect(outcome.code, BrowserActionCode.ok);
      expect(acts, 1);
    },
  );
  for (final platform in [
    TargetPlatform.windows,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
    TargetPlatform.android,
  ]) {
    test(
      '$platform human popup during takeover uses exactly one parent load',
      () async {
        final parent = _Controller();
        var loads = 0;
        when(
          () => parent.loadUrl(urlRequest: any(named: 'urlRequest')),
        ).thenAnswer((_) async {
          loads++;
        });
        when(() => parent.getHitTestResult()).thenAnswer(
          (_) async => InAppWebViewHitTestResult(
            type: InAppWebViewHitTestResultType.SRC_ANCHOR_TYPE,
            extra: 'https://popup.example/',
          ),
        );
        final engine = InAppWebViewBrowserSessionEngine.testing(
          platform: platform,
          hostLookup: (_) async => [InternetAddress('93.184.216.34')],
          popupCancellationFactory: (_, cancel) {
            final view = _Headless();
            when(() => view.run()).thenAnswer((_) async {
              await cancel(parent, _main('https://popup.example/'));
            });
            when(() => view.dispose()).thenAnswer((_) async {});
            return view;
          },
        );
        addTearDown(engine.dispose);
        final session = BrowserSession.create(id: 'human-$platform', runId: 1);
        engine.attachController(session, parent);
        engine.setUserTakeover(session.id, true);
        if (platform == TargetPlatform.iOS ||
            platform == TargetPlatform.macOS) {
          final link = _applePopup(platform);
          expect(link.hasGesture, isNull);
          expect(link.navigationType, NavigationType.LINK_ACTIVATED);
          expect(
            _applePopup(platform, link: false).navigationType,
            NavigationType.OTHER,
          );
        }
        expect(
          await (platform == TargetPlatform.iOS ||
                  platform == TargetPlatform.macOS
              ? engine.nativeCreateWindowRequested(
                  session.id,
                  _applePopup(platform),
                )
              : engine.nativePopupRequested(
                  session.id,
                  Uri.parse('https://popup.example/'),
                  hasGesture: true,
                )),
          isFalse,
        );
        expect(
          engine.tabMetadata(session.id).containsKey('popup_limit'),
          isFalse,
        );
        if (platform == TargetPlatform.android) {
          expect(loads, 1);
          when(() => parent.getHitTestResult()).thenAnswer(
            (_) async => InAppWebViewHitTestResult(
              type: InAppWebViewHitTestResultType.UNKNOWN_TYPE,
            ),
          );
          await engine.nativePopupRequested(
            session.id,
            Uri.parse('https://popup.example/wrong'),
            hasGesture: true,
          );
          expect(loads, 1, reason: 'a script cannot replay a guessed URL');
        } else {
          expect(loads, 0, reason: 'the plugin owns the sole replay');
          expect(
            await engine.nativeNavigationOverrideRequested(
              session.id,
              _main('https://popup.example/'),
            ),
            NavigationActionPolicy.ALLOW,
          );
        }
        if (platform == TargetPlatform.iOS ||
            platform == TargetPlatform.macOS) {
          expect(
            await engine.nativeCreateWindowRequested(
              session.id,
              _applePopup(platform, link: false),
            ),
            isTrue,
            reason: 'a script popup must be adopted only to cancel',
          );
          expect(
            engine.tabMetadata(session.id)['popup_limit'],
            'popup_unsupported',
          );
        }
        engine.setUserTakeover(session.id, false);
        if (platform == TargetPlatform.iOS ||
            platform == TargetPlatform.macOS) {
          await engine.nativeCreateWindowRequested(
            session.id,
            _applePopup(platform),
          );
        } else {
          await engine.nativePopupRequested(
            session.id,
            Uri.parse('https://popup.example/'),
            hasGesture: true,
          );
        }
        expect(
          engine.tabMetadata(session.id)['popup_limit'],
          'popup_unsupported',
        );
      },
    );
  }
  test(
    'handback clears only its group even when it has no active tab',
    () async {
      final child = _Controller();
      final view = _Headless();
      when(() => view.run()).thenAnswer((_) async {});
      when(() => view.dispose()).thenAnswer((_) async {});
      when(() => view.webViewController).thenReturn(child);
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        headlessViewFactory: () => view,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(id: 'handback', runId: 1);
      final other = BrowserSession.create(id: 'other-human', runId: 2);
      engine.attachController(session, _Controller());
      engine.attachController(other, _Controller());
      engine.setUserTakeover(session.id, true);
      engine.setUserTakeover(other.id, true);
      final tabs = await engine.tabs(session, action: 'list');
      await engine.tabs(
        session,
        action: 'close',
        tabId: tabs['active_tab_id'] as String,
      );
      expect(engine.currentLiveTabSelection(session.id), isNull);
      // _activeSession throws here. Handback belongs to the surviving group.
      expect(() => engine.setUserTakeover(session.id, false), returnsNormally);
      when(
        () => child.loadUrl(urlRequest: any(named: 'urlRequest')),
      ).thenAnswer((_) async {
        engine.nativeNavigationStarted(engine.nativeSessionIds.last);
        engine.nativeNavigationCompleted(engine.nativeSessionIds.last);
      });
      await engine.tabs(
        session,
        action: 'open',
        url: Uri.parse('https://child.example/'),
      );
      await engine.nativePopupRequested(
        engine.nativeSessionIds.last,
        Uri.parse('https://popup.example/'),
        hasGesture: true,
      );
      expect(
        engine.tabMetadata(session.id)['popup_limit'],
        'popup_unsupported',
      );
      await engine.nativePopupRequested(
        other.id,
        Uri.parse('https://popup.example/'),
        hasGesture: true,
      );
      expect(engine.tabMetadata(other.id).containsKey('popup_limit'), isFalse);
    },
  );

  test(
    'WebView pending dialog cancels native navigation and refuses a wrong page answer',
    () async {
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(id: 'identity', runId: 1);
      engine.attachController(session, _Controller());
      final tabs = await engine.tabs(session, action: 'list');
      final tab = tabs['active_tab_id'] as String;
      final answer = engine.nativeConfirmRequested(session.id, 'Continue?');
      final pending = await engine.pendingTabDialog(session, tab);
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://public.example/'),
        ),
        NavigationActionPolicy.CANCEL,
      );
      await expectLater(
        engine.answerTabDialog(
          session,
          tabId: tab,
          pageId: 'wrong-page',
          dialogId: pending['dialog_id'] as String,
          accept: true,
        ),
        throwsA(
          isA<BrowserSessionException>().having(
            (e) => e.errorType,
            'code',
            'browser_dialog_changed',
          ),
        ),
      );
      expect((await engine.pendingTabDialog(session, tab))['pending'], isTrue);
      await engine.answerTabDialog(
        session,
        tabId: tab,
        pageId: pending['page_id'] as String,
        dialogId: pending['dialog_id'] as String,
        accept: false,
      );
      expect(await answer, isFalse);
    },
  );

  test('WebView retained ref cannot act with another page id', () async {
    final controller = _Controller();
    when(
      () => controller.evaluateJavascript(
        source: any(named: 'source'),
        contentWorld: any(named: 'contentWorld'),
      ),
    ).thenAnswer(
      (_) async => {
        'doc': 'a' * 32,
        'rev': 1,
        'url': 'https://public.example/',
        'title': 'Page',
        'text': '',
        'truncated': false,
        'offset': 0,
        'viewport': {
          'w': 400,
          'h': 600,
          'dpr': 1,
          'scrollX': 0,
          'scrollY': 0,
          'scrollHeight': 600,
        },
        'nodes': [
          {
            'ref': 'e1',
            'role': 'button',
            'name': 'Go',
            'depth': 0,
            'actionable': true,
            'view': 'visible',
          },
        ],
        'frames': <Object>[],
        'scrollRoots': <Object>[],
      },
    );
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
    );
    addTearDown(engine.dispose);
    final session = BrowserSession.create(id: 'ref-page', runId: 1);
    engine.attachController(session, controller);
    await engine.tabs(session, action: 'list');
    await engine.snapshot(session);
    await expectLater(
      engine.act(
        session,
        BrowserActionRequest(doc: 'b' * 32, ref: 'e1', action: 'click'),
      ),
      throwsA(isA<BrowserTabException>()),
    );
  });
  test(
    'Windows popup spam cannot renew overflow beyond fifteen seconds',
    () async {
      final start = DateTime.utc(2026, 10, 9);
      var now = start;
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        now: () => now,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(id: 'spam-cap', runId: 1);
      engine.attachController(session, _Controller());
      for (final second in [0, 4, 8, 12, 14, 15, 16]) {
        now = start.add(Duration(seconds: second));
        for (var i = 0; i < 33; i++) {
          await engine.nativePopupRequested(
            session.id,
            Uri.parse('https://popup.example/$second/$i'),
          );
        }
        expect(
          await engine.nativeNavigationOverrideRequested(
            session.id,
            _main('https://unrelated.example/'),
          ),
          second < 15
              ? NavigationActionPolicy.CANCEL
              : NavigationActionPolicy.ALLOW,
          reason: 'broad blocking ends at the first overflow plus 15 seconds',
        );
      }
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://popup.example/14/0'),
        ),
        NavigationActionPolicy.CANCEL,
        reason: 'exact fences still work after the overflow cap',
      );
      await engine.nativePopupRequested(
        session.id,
        Uri.parse('https://popup.example/fresh'),
      );
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://popup.example/fresh'),
        ),
        NavigationActionPolicy.CANCEL,
      );
    },
  );

  test('Windows replay fence returns a fast typed navigation block', () async {
    final parent = _Controller();
    when(
      () => parent.getUrl(),
    ).thenAnswer((_) async => WebUri('https://parent.example/'));
    final engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.windows,
      hostLookup: (_) async => [InternetAddress('93.184.216.34')],
    );
    addTearDown(engine.dispose);
    final session = BrowserSession.create(id: 'fenced-navigation', runId: 1);
    engine.attachController(session, parent);
    final target = Uri.parse('https://popup.example/');
    await engine.nativePopupRequested(session.id, target);
    when(() => parent.loadUrl(urlRequest: any(named: 'urlRequest'))).thenAnswer(
      (_) async {
        expect(
          await engine.nativeNavigationOverrideRequested(
            session.id,
            _main(target.toString()),
          ),
          NavigationActionPolicy.CANCEL,
        );
      },
    );
    // A refused load must complete before the engine's 15-second deadline.
    final result = await engine
        .openUrl(sessionId: session.id, runId: session.runId, url: target)
        .timeout(const Duration(seconds: 1));
    expect(result.status, BrowserNavigationStatus.blocked);
    expect(result.errorType, 'popup_replay_fenced');
    expect(result.url, target);
    await engine.nativePopupRequested(session.id, target);
    final next = Uri.parse('https://next.example/');
    when(() => parent.loadUrl(urlRequest: any(named: 'urlRequest'))).thenAnswer(
      (_) async {
        expect(
          await engine.nativeNavigationOverrideRequested(
            session.id,
            _main(target.toString()),
          ),
          NavigationActionPolicy.CANCEL,
        );
        engine.nativeNavigationStarted(session.id);
        engine.nativeNavigationCompleted(session.id);
        when(() => parent.getUrl()).thenAnswer((_) async => WebUri.uri(next));
      },
    );
    final unrelated = await engine.openUrl(
      sessionId: session.id,
      runId: session.runId,
      url: next,
    );
    expect(
      unrelated.isSuccess,
      isTrue,
      reason: 'a delayed popup cannot finish a different load',
    );
  });

  test(
    'Windows fences match exact fragments, expire and fail closed on overflow',
    () async {
      var now = DateTime.utc(2026, 10, 9);
      final engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.windows,
        now: () => now,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      addTearDown(engine.dispose);
      final session = BrowserSession.create(id: 'bounded-fences', runId: 1);
      engine.attachController(session, _Controller());
      await engine.nativePopupRequested(
        session.id,
        Uri.parse('https://popup.example/#child'),
      );
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://popup.example/#other'),
        ),
        NavigationActionPolicy.ALLOW,
      );
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://popup.example/#child'),
        ),
        NavigationActionPolicy.CANCEL,
      );
      for (var i = 0; i < 33; i++) {
        await engine.nativePopupRequested(
          session.id,
          Uri.parse('https://popup.example/$i'),
        );
      }
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://overflow.example/'),
        ),
        NavigationActionPolicy.CANCEL,
      );
      now = now.add(const Duration(seconds: 6));
      expect(
        await engine.nativeNavigationOverrideRequested(
          session.id,
          _main('https://popup.example/0'),
        ),
        NavigationActionPolicy.ALLOW,
      );
    },
  );
}
