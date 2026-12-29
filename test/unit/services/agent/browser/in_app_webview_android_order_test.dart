// SPDX-License-Identifier: MIT
// Models flutter_inappwebview_android
// 1.1.3 + Chromium WebView callback order for a main-frame server redirect.
// InAppWebViewClient.shouldOverrideUrlLoading returns true (cancel) for every
// main-frame request; Dart ALLOW re-issues webView.loadUrl(hop). The cancelled
// request finishes with ERR_ABORTED, for which AwWebContentsObserver posts
// onPageFinished(url) "for backwards compatibility". onPageStarted and
// doUpdateVisitedHistory fire only when the re-issued load commits.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

class _Controller extends PlatformInAppWebViewController {
  _Controller()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'probe-view'),
      );

  late _View view;
  Uri? committed;
  Uri? pending;
  final redirects = <Uri, Uri>{};
  Duration commitDelay = const Duration(milliseconds: 50);
  final events = <String>[];
  void Function(Uri)? afterCommitStop;
  void Function(Uri)? onLoad;
  void Function(Uri)? onCommit;
  int stops = 0;
  bool normalizeEmptyPath = false;
  Uri Function(Uri)? canonicalize;
  bool emitHistory = true;
  int evaluations = 0;
  void Function()? onUrlRead;
  @override
  Future<void> stopLoading() async {
    stops++;
    pending = null;
  }

  InAppWebViewController get native =>
      InAppWebViewController.fromPlatform(platform: this);

  @override
  Future<WebUri?> getUrl() async {
    onUrlRead?.call();
    final visible = pending ?? committed;
    return visible == null ? null : WebUri.uri(visible);
  }

  @override
  Future<String?> getTitle() async => 'probe';
  void Function()? onCanGoBack;
  @override
  Future<bool> canGoBack() async {
    final hook = onCanGoBack;
    onCanGoBack = null;
    hook?.call();
    return true;
  }

  @override
  Future<bool> canGoForward() async => true;
  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    evaluations++;
    return true;
  }

  @override
  Future<void> reload() async => _nativeLoad(committed!);

  void _nativeLoad(Uri target) {
    target = canonicalize?.call(target) ?? target;
    if (normalizeEmptyPath && target.path.isEmpty) {
      target = target.replace(path: '/');
    }
    pending = target;
    events.add('loadUrl ${target.host}');
    onLoad?.call(target);
    final hop = redirects[target];
    if (hop != null) {
      // Native cancels synchronously and posts the decision request to Dart.
      final decision = view.params.shouldOverrideUrlLoading!(
        native,
        NavigationAction(
          request: URLRequest(url: WebUri.uri(hop)),
          isForMainFrame: true,
          isRedirect: true,
          hasGesture: false,
        ),
      );
      pending = null;
      events.add('aborted-onLoadStop ${hop.host}');
      view.params.onLoadStop?.call(native, WebUri.uri(hop));
      unawaited(
        decision.then((policy) {
          events.add('decision ${hop.host} $policy');
          if (policy == NavigationActionPolicy.ALLOW) _nativeLoad(hop);
        }),
      );
      return;
    }
    unawaited(
      Future<void>.delayed(commitDelay, () async {
        if (pending != target || view.closes != 0) return;
        pending = null;
        committed = target;
        events.add('commit ${target.host}');
        view.params.onLoadStart?.call(native, WebUri.uri(target));
        if (emitHistory) {
          view.params.onUpdateVisitedHistory?.call(
            native,
            WebUri.uri(target),
            false,
          );
        }
        onCommit?.call(target);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        events.add('onLoadStop ${target.host}');
        view.params.onLoadStop?.call(native, WebUri.uri(target));
        afterCommitStop?.call(target);
      }),
    );
  }

  void rendererNavigate(Uri target, {bool gesture = true}) {
    final decision = view.params.shouldOverrideUrlLoading!(
      native,
      NavigationAction(
        request: URLRequest(url: WebUri.uri(target)),
        isForMainFrame: true,
        isRedirect: false,
        hasGesture: gesture,
      ),
    );
    events.add('aborted-onLoadStop ${target.host}');
    view.params.onLoadStop?.call(native, WebUri.uri(target));
    unawaited(
      decision.then((policy) {
        events.add('decision ${target.host} $policy');
        if (policy == NavigationActionPolicy.ALLOW) _nativeLoad(target);
      }),
    );
  }

  void pageHistory(Uri target) {
    committed = target;
    events.add('history ${target.host}${target.path}');
    view.params.onUpdateVisitedHistory?.call(native, WebUri.uri(target), false);
  }

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async => _nativeLoad(urlRequest.url!.uriValue);
}

class _View extends PlatformHeadlessInAppWebView {
  _View(super.params, this.controller) : super.implementation() {
    controller.view = this;
  }
  final _Controller controller;
  int closes = 0;
  @override
  String get id => 'probe-view';
  @override
  PlatformInAppWebViewController get webViewController => controller;
  @override
  Future<void> run() async {}
  @override
  Future<void> dispose() async {
    closes++;
  }
}

class _Platform extends InAppWebViewPlatform {
  final controller = _Controller();
  late _View view;
  @override
  PlatformHeadlessInAppWebView createPlatformHeadlessInAppWebView(
    PlatformHeadlessInAppWebViewCreationParams params,
  ) => view = _View(params, controller);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('unboundchat/android_browser_actions');
  late _Platform platform;
  late InAppWebViewBrowserSessionEngine engine;
  late FutureOr<void> Function(String)? lookupHook;
  late FutureOr<Object?> Function(String)? actionHook;
  var stableDelay = Duration.zero;
  final source = Uri.parse('https://old.example/');
  final redirect = Uri.parse('https://en.wikipedia.org/');
  final target = Uri.parse('https://en.wikipedia.org/wiki/Main_Page');
  setUp(() {
    platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    lookupHook = null;
    actionHook = null;
    stableDelay = Duration.zero;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'bind') return true;
          if (call.method != 'call') return null;
          final method = (call.arguments as Map)['method'] as String;
          if (method == 'snapshot') {
            return jsonEncode({
              'doc': 'a' * 32,
              'rev': 1,
              'url': platform.controller.committed.toString(),
              'title': 't',
              'text': 'x',
              'viewport': {
                'w': 412,
                'h': 915,
                'dpr': 1,
                'scrollX': 0,
                'scrollY': 0,
                'scrollHeight': 915,
              },
              'nodes': [
                {
                  'ref': 'e1',
                  'role': 'link',
                  'depth': 0,
                  'name': 'Link',
                  'actionable': true,
                  'view': 'visible',
                  'href': 'https://target.example/',
                },
              ],
              'frames': <Object>[],
              'scrollRoots': <String>[],
              'truncated': false,
              'offset': 0,
            });
          }
          if (method == 'waitStable') {
            await Future<void>.delayed(stableDelay);
            await actionHook?.call(method);
            return true;
          }
          if (method == 'act') {
            final result = await actionHook?.call(method);
            if (result != null) return result;
            return jsonEncode({
              'ok': true,
              'code': 'OK',
              'beforeRev': 1,
              'afterRev': 2,
              'url': source.toString(),
              'navigated': true,
              'changedRefs': <String>[],
            });
          }
          return true;
        });
    engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      hostLookup: (host) async {
        await lookupHook?.call(host);
        await Future<void>.delayed(const Duration(milliseconds: 2));
        return [InternetAddress('93.184.216.34')];
      },
    );
  });
  tearDown(() async {
    await engine.dispose();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });
  Future<BrowserNavigationResult> open(Uri url, {String id = 's'}) =>
      engine.openUrl(sessionId: id, runId: 1, url: url);
  final request = BrowserActionRequest(
    doc: 'a' * 32,
    ref: 'e1',
    action: 'click',
  );

  for (final change in ['click', 'pushState']) {
    test('reload uses live URL after $change with fragment', () async {
      final session = (await open(source)).session!;
      final live = source.replace(path: '/next', fragment: 'section');
      if (change == 'click') {
        await engine.snapshot(session);
        actionHook = (method) {
          if (method == 'act') platform.controller.rendererNavigate(live);
          return null;
        };
        expect((await engine.act(session, request)).code, BrowserActionCode.ok);
      } else {
        platform.controller.pageHistory(live);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(session.currentUrl, source);
      final result = await engine
          .reload(session)
          .timeout(const Duration(seconds: 2));
      expect(result.isSuccess, isTrue);
      expect(result.url, live);
      expect((await engine.snapshot(result.session!)).url, live);
    });
  }
  for (final pair in [
    ['https://bücher.example/', 'https://xn--bcher-kva.example/'],
    [
      "https://old.example/search?q=it's",
      'https://old.example/search?q=it%27s',
    ],
  ]) {
    test('page start accepts native URL form ${pair.first}', () async {
      final native = Uri.parse(pair.last);
      platform.controller.canonicalize = (_) => native;
      final result = await open(
        Uri.parse(pair.first),
      ).timeout(const Duration(seconds: 2));
      expect(result.isSuccess, isTrue);
      expect(result.url, native);
      expect((await engine.snapshot(result.session!)).url, native);
      // A second open of the same logical URL is also an owned load. Its
      // native start must not be mistaken for the previous document's start.
      final repeated = await open(
        Uri.parse(pair.first),
      ).timeout(const Duration(seconds: 2));
      expect(repeated.isSuccess, isTrue);
      expect(repeated.url, native);
    });
  }
  test('completed blocked hop does not hide a later POST page start', () async {
    await open(source);
    final c = platform.controller;
    final blocked = await c.view.params.shouldOverrideUrlLoading!(
      c.native,
      NavigationAction(
        request: URLRequest(url: WebUri('http://10.0.0.2/')),
        isForMainFrame: true,
        hasGesture: true,
      ),
    );
    expect(blocked, NavigationActionPolicy.CANCEL);
    final before = c.evaluations;
    // Android does not send shouldOverrideUrlLoading for a POST. This load
    // must create its own owner after the previous hop was cancelled.
    c.emitHistory = false;
    c._nativeLoad(source.replace(path: '/posted'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(c.evaluations, greaterThan(before));
    expect(c.committed, source.replace(path: '/posted'));
  });
  test('quarantined existing view closes and frees the Android slot', () async {
    await open(source);
    final oldView = platform.view;
    platform.controller.pageHistory(Uri.parse('http://10.0.0.2/'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(oldView.closes, 1);
    expect(platform.controller.stops, 1);
    expect((await open(target, id: 'next')).isSuccess, isTrue);
    expect(oldView.closes, 1);
  });

  for (final delay in [0, 50]) {
    test(
      'Android 301 first load waits for target commit ($delay ms)',
      () async {
        final c = platform.controller;
        c.commitDelay = Duration(milliseconds: delay);
        c.redirects[redirect] = target;
        final result = await open(redirect);
        expect(result.status, BrowserNavigationStatus.completed);
        expect(c.committed, target, reason: c.events.join('\n'));
        expect(result.url, target);
        expect((await engine.snapshot(result.session!)).url, target);
      },
    );
  }
  test('Android accepts native slash on an empty-path URL', () async {
    platform.controller.normalizeEmptyPath = true;
    final result = await open(
      Uri.parse('https://old.example'),
    ).timeout(const Duration(seconds: 2));
    expect(result.isSuccess, isTrue);
    expect(result.url, source);
  });
  for (final timing in ['completion', 'result']) {
    test('URL churn at $timing ends as unknown within a bound', () async {
      final c = platform.controller;
      var revision = 0;
      void churn() {
        c.onUrlRead = () =>
            c.pageHistory(source.replace(query: 'tick=${revision++}'));
      }

      c.afterCommitStop = (_) {
        if (timing == 'completion') {
          churn();
        } else {
          c.onCanGoBack = churn;
        }
      };
      final result = await open(source).timeout(const Duration(seconds: 2));
      expect(result.status, BrowserNavigationStatus.timedOut);
      expect(result.errorType, 'timeout');
      expect(platform.view.closes, 1);
    });
  }

  test('Android checks and follows every 301 hop', () async {
    final middle = Uri.parse('https://middle.example/');
    platform.controller.redirects.addAll({redirect: middle, middle: target});
    final result = await open(redirect);
    expect(result.isSuccess, isTrue);
    expect(platform.controller.committed, target);
    expect(result.url, target);
  });
  test('Android first-load script redirect waits for new document', () async {
    platform.controller.onCommit = (url) {
      if (url == source) {
        platform.controller.rendererNavigate(target, gesture: false);
      }
    };
    final result = await open(source);
    expect(result.isSuccess, isTrue);
    expect(platform.controller.committed, target);
    expect(result.url, target);
  });
  test('replaceState before load-stop keeps the same document', () async {
    final normalized = source.replace(query: 'utm=1');
    platform.controller.onCommit = (_) =>
        platform.controller.pageHistory(normalized);
    final result = await open(source).timeout(const Duration(seconds: 2));
    expect(result.isSuccess, isTrue);
    expect(result.url, normalized);
    expect((await engine.snapshot(result.session!)).url, normalized);
  });

  test('Android late old stop cannot finish the new document', () async {
    await open(source);
    final c = platform.controller;
    c.onCommit = (_) =>
        c.view.params.onLoadStop?.call(c.native, WebUri.uri(source));
    final result = await open(target);
    expect(result.isSuccess, isTrue);
    expect(c.events.last, 'onLoadStop ${target.host}');
  });

  test('Android existing-session 301 snapshot reads target page', () async {
    await open(source);
    platform.controller.redirects[redirect] = target;
    final result = await open(redirect);
    expect(result.isSuccess, isTrue);
    expect((await engine.snapshot(result.session!)).url, target);
  });
  for (final stable in [10, 200]) {
    test('Android link click waits for commit (stable $stable ms)', () async {
      final session = (await open(source)).session!;
      stableDelay = Duration(milliseconds: stable);
      actionHook = (method) {
        if (method == 'act') platform.controller.rendererNavigate(target);
        return null;
      };
      await engine.snapshot(session);
      final result = await engine.act(session, request);
      expect(result.code, BrowserActionCode.ok);
      expect(platform.controller.committed, target);
      expect(result.url, target);
    });
  }
  test('old page pushState cannot finish pending agent open', () async {
    await open(source);
    final c = platform.controller;
    c.onLoad = (_) => c.pageHistory(source.replace(path: '/tick'));
    final result = await open(target);
    expect(result.isSuccess, isTrue);
    expect(c.committed, target);
    expect((await engine.snapshot(result.session!)).url, target);
  });
  for (final timing in ['after-stop', 'result-window']) {
    test('replaceState $timing keeps completed load successful', () async {
      final c = platform.controller;
      final normalized = source.replace(query: 'utm=1');
      c.afterCommitStop = (_) {
        if (timing == 'result-window') {
          c.onCanGoBack = () => c.pageHistory(normalized);
        } else {
          scheduleMicrotask(() => c.pageHistory(normalized));
        }
      };
      final result = await open(source);
      expect(result.status, BrowserNavigationStatus.completed);
      expect(result.url, normalized);
      expect(platform.view.closes, 0);
    });
  }
  test('failed first load closes despite page history changing', () async {
    final c = platform.controller;
    c.afterCommitStop = (_) {
      c.onCanGoBack = () => c.pageHistory(Uri.parse('http://10.0.0.2/'));
    };
    final result = await open(source);
    expect(result.isSuccess, isFalse);
    expect(result.errorType, 'blocked_url_host');
    expect(platform.view.closes, 1);
    c.afterCommitStop = null;
    expect((await open(target, id: 'next')).isSuccess, isTrue);
  });
  test('two failed initial agent opens release the session', () async {
    final loading = Completer<void>();
    platform.controller.onLoad = (_) => loading.complete();
    final first = open(source);
    await loading.future;
    platform.controller.onLoad = (_) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'navigation_failed',
      );
    };
    final next = await open(target);
    expect((await first).isSuccess, isFalse);
    expect(next.isSuccess, isFalse);
    expect(platform.view.closes, 1);
    platform.controller.onLoad = null;
    expect((await open(target, id: 'next')).isSuccess, isTrue);
  });

  test('new agent open holds session when first open is replaced', () async {
    final loading = Completer<void>();
    platform.controller.onLoad = (_) {
      if (!loading.isCompleted) loading.complete();
    };
    final first = open(source);
    await loading.future;
    final next = await open(target);
    expect((await first).isSuccess, isFalse);
    expect(next.isSuccess, isTrue);
    expect(platform.view.closes, 0);
  });
  test(
    'post-click blocked redirect is unknown and marks service state',
    () async {
      final service = AgentBrowserSessionService(engine: engine);
      addTearDown(service.dispose);
      final session = (await service.openUrl(
        runId: 1,
        url: source.toString(),
      )).session!;
      actionHook = (method) {
        if (method == 'act') {
          platform.controller.rendererNavigate(Uri.parse('http://10.0.0.2/'));
        }
        return null;
      };
      await service.snapshot(runId: 1, sessionId: session.id);
      final result = await service.act(
        runId: 1,
        sessionId: session.id,
        request: request,
      );
      expect(result.code, BrowserActionCode.timeout);
      expect(result.detail, 'blocked_url_host');
      expect(service.pageStateUnknown(session.id), isTrue);
    },
  );
  test(
    'post-click history during source DNS is unknown, not blocked',
    () async {
      final session = (await open(source)).session!;
      actionHook = (method) {
        if (method == 'act') platform.controller.rendererNavigate(target);
        if (method == 'waitStable') {
          lookupHook = (_) {
            lookupHook = null;
            platform.controller.pageHistory(target.replace(fragment: 'next'));
          };
        }
        return null;
      };
      await engine.snapshot(session);
      final result = await engine.act(session, request);
      expect(result.code, BrowserActionCode.timeout);
      expect(result.detail, 'browser_engine_unavailable');
    },
  );
  test('post-click replacement is unknown with detail', () async {
    final session = (await open(source)).session!;
    actionHook = (method) async {
      if (method == 'act') platform.controller.rendererNavigate(target);
      if (method == 'waitStable') await open(source.replace(path: '/new'));
      return null;
    };
    await engine.snapshot(session);
    final result = await engine.act(session, request);
    expect(result.code, BrowserActionCode.timeout);
    expect(result.detail, 'browser_engine_unavailable');
  });
  test('blocked post-load history stops page and denies later reads', () async {
    final session = (await open(source)).session!;
    platform.controller.pageHistory(Uri.parse('http://10.0.0.2/'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(platform.controller.stops, 1);
    await expectLater(
      engine.snapshot(session),
      throwsA(isA<BrowserSessionException>()),
    );
  });

  test('pre-click refusal still throws blocked', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => false);
    final session = (await open(source)).session!;
    await expectLater(
      engine.act(session, request),
      throwsA(isA<BrowserSessionException>()),
    );
  });
}
