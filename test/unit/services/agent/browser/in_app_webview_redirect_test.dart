// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_v2_capabilities.dart';
import 'package:unboundchat/services/agent/browser/in_app_webview_browser_session_engine.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../helpers/test_database.dart';

// Use the plugin's platform fake so all production callbacks are installed.
class _Controller extends PlatformInAppWebViewController {
  _Controller()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'redirect-view'),
      );

  late _View view;
  Uri url = Uri.parse('about:blank');
  List<Uri> hops = [];
  bool serverRedirect = true;
  String readyState = 'loading';
  int timeOrigin = 1;
  Object? readinessError;
  Future<Object?> Function()? readinessSample;
  Uri? finalWithoutOverride;
  Future<void> Function(Uri)? navigateOverride;
  FutureOr<void> Function()? initialize;
  final decisions = <NavigationActionPolicy?>[];

  InAppWebViewController get native =>
      InAppWebViewController.fromPlatform(platform: this);

  @override
  Future<WebUri?> getUrl() async => WebUri.uri(url);
  @override
  Future<void> stopLoading() async {}
  @override
  Future<String?> getTitle() async => 'Redirect target';
  @override
  Future<bool> canGoBack() async => true;
  @override
  Future<bool> canGoForward() async => true;
  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    if (source == 'document.readyState' ||
        source.contains('performance.timeOrigin')) {
      final error = readinessError;
      readinessError = null;
      if (error != null) throw error;
      if (source == 'document.readyState') return readyState;
      final sample = readinessSample;
      readinessSample = null;
      if (sample != null) return sample();
      return jsonEncode({
        'readyState': readyState,
        'url': url.toString(),
        'timeOrigin': timeOrigin,
      });
    }
    await initialize?.call();
    if (source.contains('return b.snapshot(')) {
      return {
        'doc': 'a' * 32,
        'rev': 1,
        'url': url.toString(),
        'title': 'Redirect target',
        'text': 'Public page',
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
      };
    }
    return true;
  }

  void history(Uri target) {
    url = target;
    view.params.onUpdateVisitedHistory?.call(native, WebUri.uri(url), false);
  }

  Future<NavigationActionPolicy?> check(
    Uri target, {
    bool mainFrame = true,
    bool gesture = false,
  }) => view.params.shouldOverrideUrlLoading!(
    native,
    NavigationAction(
      request: URLRequest(url: WebUri.uri(target)),
      isForMainFrame: mainFrame,
      isRedirect: gesture ? false : serverRedirect,
      hasGesture: gesture,
    ),
  );

  Future<void> navigate(Uri target) async {
    if (navigateOverride != null) return navigateOverride!(target);
    url = target;
    view.params.onLoadStart?.call(native, WebUri.uri(target));
    for (final hop in hops) {
      final decision = await check(hop);
      decisions.add(decision);
      if (decision == NavigationActionPolicy.CANCEL) return;
      history(hop);
      view.params.onLoadStart?.call(native, WebUri.uri(hop));
    }
    if (finalWithoutOverride != null) url = finalWithoutOverride!;
    view.params.onLoadStop?.call(native, WebUri.uri(url));
  }

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) => navigate(urlRequest.url!.uriValue);
  @override
  Future<void> goBack() => navigate(Uri.parse('https://source.example/back'));
  @override
  Future<void> goForward() =>
      navigate(Uri.parse('https://source.example/forward'));
  @override
  Future<void> reload() => navigate(url);
}

class _View extends PlatformHeadlessInAppWebView {
  _View(super.params, this.controller) : super.implementation() {
    controller.view = this;
  }
  final _Controller controller;
  int closes = 0;
  @override
  String get id => 'redirect-view';
  @override
  PlatformInAppWebViewController get webViewController => controller;
  @override
  Future<void> run() async {
    params.onLoadStop?.call(controller.native, WebUri('about:blank'));
  }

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
  late List<InternetAddress> Function(String)? addresses;
  final lookups = <String>[];
  final logs = <String>[];
  setUp(() {
    platform = _Platform();
    InAppWebViewPlatform.instance = platform;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => false);
    logs.clear();
    lookups.clear();
    lookupHook = null;
    addresses = null;
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      logs.add('$event $data');
    });
    engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.android,
      hostLookup: (host) async {
        lookups.add(host);
        await lookupHook?.call(host);
        return addresses?.call(host) ?? [InternetAddress('93.184.216.34')];
      },
    );
  });
  tearDown(() async {
    await engine.dispose();
    AppLogger.instance.clearBreadcrumbSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('iOS continues allowed redirect chain to final page', () async {
    await engine.dispose();
    engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.iOS,
      hostLookup: (_) async => [InternetAddress('93.184.216.34')],
    );
    final target = Uri.parse('https://target.example/final');
    platform.controller.hops = [Uri.parse('https://middle.example/'), target];
    final result = await engine.openUrl(
      sessionId: 'ios',
      runId: 1,
      url: Uri.parse('https://source.example/'),
    );
    expect(result.isSuccess, isTrue);
    expect(result.url, target);
    expect(platform.controller.decisions, [
      NavigationActionPolicy.ALLOW,
      NavigationActionPolicy.ALLOW,
    ]);
  });

  test('iOS bootstrap allowance ends at the first public document', () async {
    await engine.dispose();
    engine = InAppWebViewBrowserSessionEngine.testing(
      platform: TargetPlatform.iOS,
      hostLookup: (_) async => [InternetAddress('93.184.216.34')],
    );
    final result = await engine.openUrl(
      sessionId: 'ios',
      runId: 1,
      url: Uri.parse('https://source.example/'),
    );
    expect(result.isSuccess, isTrue);
    expect(
      await platform.controller.check(Uri.parse('data:text/html,private')),
      NavigationActionPolicy.CANCEL,
    );
  });

  test('Android admits only exact local child documents', () async {
    for (final value in ['about:blank', 'about:srcdoc']) {
      expect(
        await engine.navigationBlockError(Uri.parse(value), isMainFrame: false),
        isNull,
      );
      expect(
        await engine.navigationBlockError(Uri.parse(value), isMainFrame: true),
        'unsupported_url_scheme',
      );
    }
    for (final value in [
      'data:text/html,x',
      'file:///tmp/x',
      'about:config',
      'about:blank?x',
    ]) {
      for (final main in [false, true]) {
        expect(
          await engine.navigationBlockError(
            Uri.parse(value),
            isMainFrame: main,
          ),
          'unsupported_url_scheme',
        );
      }
    }
    expect(
      await engine.navigationBlockError(
        Uri.parse('http://127.0.0.1/x'),
        isMainFrame: false,
      ),
      'blocked_url_host',
    );
  });

  for (final (previous, destination) in [
    ('about:blank', 'https://target.example/new'),
    ('https://source.example/old', 'https://target.example/new'),
    ('https://source.example/old', 'https://source.example/old'),
  ]) {
    test(
      'Windows readiness waits for commit after $previous to $destination',
      () async {
        await engine.dispose();
        engine = InAppWebViewBrowserSessionEngine.testing(
          // Exercise WebView2 request-stage callback ordering in the shared
          // navigation code without requiring a native Windows environment.
          platform: TargetPlatform.iOS,
          hostLookup: (_) async => [InternetAddress('93.184.216.34')],
        );
        if (previous != 'about:blank') {
          expect(
            (await engine.openUrl(
              sessionId: 'delayed',
              runId: 1,
              url: Uri.parse(previous),
            )).isSuccess,
            isTrue,
          );
        }
        final controller = platform.controller;
        controller.readyState = 'complete';
        final started = Completer<void>();
        controller.navigateOverride = (target) async {
          // Windows reports request start while the previous document survives.
          platform.view.params.onLoadStart?.call(
            controller.native,
            WebUri.uri(target),
          );
          started.complete();
        };
        var completed = false;
        final target = Uri.parse(destination);
        final pending = engine
            .openUrl(sessionId: 'delayed', runId: 1, url: target)
            .then((result) {
              completed = true;
              return result;
            });
        await started.future;
        await Future<void>.delayed(const Duration(milliseconds: 650));
        final completedBeforeCommit = completed;
        controller.url = target;
        controller.timeOrigin++;
        controller.readyState = 'interactive';
        final result = await pending.timeout(const Duration(seconds: 3));
        expect(completedBeforeCommit, isFalse);
        expect(result.isSuccess, isTrue);
        expect(result.url, target);
        expect(platform.view.closes, 0);
      },
    );
  }

  for (final change in ['replaceState', 'pushState', 'fragment']) {
    test('usable document with $change before load-stop completes', () async {
      final controller = platform.controller;
      final start = Uri.parse('https://public.example/start');
      final target = change == 'fragment'
          ? start.replace(fragment: 'section')
          : start.resolve('/canonical');
      // Start from an already committed document to exercise the identity fence.
      expect(
        (await engine.openUrl(
          sessionId: 'early-history',
          runId: 1,
          url: start,
        )).isSuccess,
        isTrue,
      );
      final started = Completer<void>();
      controller.readyState = 'complete';
      controller.navigateOverride = (url) async {
        platform.view.params.onLoadStart?.call(
          controller.native,
          WebUri.uri(url),
        );
        // Even a matching history URL cannot make the previous document ready.
        controller.history(target);
        started.complete();
      };
      var completed = false;
      final pending = engine
          .openUrl(sessionId: 'early-history', runId: 1, url: start)
          .then((result) {
            completed = true;
            return result;
          });
      await started.future;
      await Future<void>.delayed(const Duration(milliseconds: 650));
      final completedBeforeCommit = completed;
      // Model inline history mutation after commit, with an image keeping
      // load-stop pending forever. All three changes use the history callback.
      controller.timeOrigin++;
      controller.readyState = 'interactive';
      controller.history(target);
      final result = await pending.timeout(const Duration(seconds: 3));
      expect(completedBeforeCommit, isFalse);
      expect(result.isSuccess, isTrue);
      expect(result.url, target);
      expect(platform.view.closes, 0);
    });
  }

  test(
    'previous document history cannot replace the new commit address',
    () async {
      await engine.dispose();
      engine = InAppWebViewBrowserSessionEngine.testing(
        platform: TargetPlatform.iOS,
        hostLookup: (_) async => [InternetAddress('93.184.216.34')],
      );
      final controller = platform.controller;
      final previous = Uri.parse('https://public.example/old');
      final target = previous.resolve('/new');
      expect(
        (await engine.openUrl(
          sessionId: 'old-history',
          runId: 1,
          url: previous,
        )).isSuccess,
        isTrue,
      );
      final started = Completer<void>();
      controller.readyState = 'complete';
      controller.navigateOverride = (url) async {
        platform.view.params.onLoadStart?.call(
          controller.native,
          WebUri.uri(url),
        );
        controller.history(previous.resolve('/old-canonical'));
        started.complete();
      };
      var completed = false;
      final pending = engine
          .openUrl(sessionId: 'old-history', runId: 1, url: target)
          .then((result) {
            completed = true;
            return result;
          });
      await started.future;
      await Future<void>.delayed(const Duration(milliseconds: 650));
      final completedBeforeCommit = completed;
      controller.url = target;
      controller.timeOrigin++;
      controller.readyState = 'interactive';
      final result = await pending.timeout(const Duration(seconds: 3));
      expect(completedBeforeCommit, isFalse);
      expect(result.isSuccess, isTrue);
      expect(result.url, target);
    },
  );

  test('native load-stop still accepts the start URL after history', () async {
    final controller = platform.controller;
    final start = Uri.parse('https://public.example/start');
    final target = start.resolve('/canonical');
    controller.navigateOverride = (url) async {
      controller.url = url;
      platform.view.params.onLoadStart?.call(
        controller.native,
        WebUri.uri(url),
      );
      controller.history(target);
      await Future<void>.delayed(Duration.zero);
      // Readiness remains loading: only the genuine native stop can settle it.
      platform.view.params.onLoadStop?.call(controller.native, WebUri.uri(url));
    };
    final result = await engine
        .openUrl(sessionId: 'history-stop', runId: 1, url: start)
        .timeout(const Duration(seconds: 3));
    expect(result.isSuccess, isTrue);
    expect(result.url, target);
  });

  test('Android completes a usable document without load-stop', () async {
    platform.controller.navigateOverride = (target) async {
      platform.controller.url = target;
      platform.controller.readyState = 'interactive';
      platform.view.params.onLoadStart?.call(
        platform.controller.native,
        WebUri.uri(target),
      );
    };
    final result = await engine
        .openUrl(
          sessionId: 'pending-resources',
          runId: 1,
          url: Uri.parse('https://source.example/'),
        )
        .timeout(const Duration(seconds: 2));
    expect(result.isSuccess, isTrue);
  });

  test(
    'readiness failure reports content-free diagnostics before recovery',
    () async {
      platform.controller.readinessError = StateError(
        'PRIVATE_READINESS_SENTINEL',
      );
      platform.controller.readyState = 'interactive';
      platform.controller.navigateOverride = (target) async {
        platform.controller.url = target;
        platform.view.params.onLoadStart?.call(
          platform.controller.native,
          WebUri.uri(target),
        );
      };
      final result = await engine
          .openUrl(
            sessionId: 'readiness-recovery',
            runId: 1,
            url: Uri.parse('https://source.example/'),
          )
          .timeout(const Duration(seconds: 3));
      expect(result.isSuccess, isTrue);
      expect(logs.join('\n'), contains('agent.browser_live_control.failed'));
      expect(logs.join('\n'), contains('document_readiness'));
      expect(logs.join('\n'), isNot(contains('PRIVATE_READINESS_SENTINEL')));
    },
  );

  for (final failure in ['error', 'timeout', 'empty']) {
    for (final sameUrl in [false, true]) {
      test(
        'load-stop identity failure recovers before hanging-resource navigation '
        '($failure, same URL: $sameUrl)',
        () async {
          final controller = platform.controller;
          final first = Uri.parse('https://source.example/first');
          // Keep polling unready so the injected failure belongs to native stop.
          controller.readyState = 'loading';
          controller.navigateOverride = (target) async {
            controller.url = target;
            platform.view.params.onLoadStart?.call(
              controller.native,
              WebUri.uri(target),
            );
            await Future<void>.delayed(Duration.zero);
            if (failure == 'error') {
              controller.readinessError = StateError('PRIVATE_STOP_SENTINEL');
            } else {
              controller.readinessSample = failure == 'timeout'
                  ? () => Completer<Object?>().future
                  : () async => null;
            }
            platform.view.params.onLoadStop!(
              controller.native,
              WebUri.uri(target),
            );
          };
          expect(
            (await engine.openUrl(
              sessionId: 'recover-stop',
              runId: 1,
              url: first,
            )).isSuccess,
            isTrue,
          );
          if (failure != 'empty') {
            expect(
              logs.join('\n'),
              contains(
                failure == 'timeout'
                    ? 'performance.bounded_operation.timed_out'
                    : 'agent.browser_live_control.failed',
              ),
            );
            expect(logs.join('\n'), contains('document_readiness'));
          }
          expect(logs.join('\n'), isNot(contains('PRIVATE_STOP_SENTINEL')));
          final target = sameUrl
              ? first
              : Uri.parse('https://source.example/second');
          controller.readyState = 'complete';
          final started = Completer<void>();
          controller.navigateOverride = (target) async {
            // Request start precedes commit. A remains readable, even on reload.
            platform.view.params.onLoadStart?.call(
              controller.native,
              WebUri.uri(target),
            );
            started.complete();
          };
          var completed = false;
          final pending = engine
              .openUrl(sessionId: 'recover-stop', runId: 1, url: target)
              .then((result) {
                completed = true;
                return result;
              });
          await started.future;
          await Future<void>.delayed(const Duration(milliseconds: 650));
          final completedBeforeCommit = completed;
          controller.url = target;
          controller.timeOrigin++;
          controller.readyState = 'interactive';
          // B has a hanging image: no native load-stop will arrive.
          final result = await pending.timeout(const Duration(seconds: 3));
          expect(completedBeforeCommit, isFalse);
          expect(result.isSuccess, isTrue);
          expect(result.url, target);
          expect(platform.view.closes, 0);
        },
      );
    }
  }

  test('first load keeps a server redirect in the same navigation', () async {
    final target = Uri.parse('https://target.example/final');
    platform.controller.hops = [target];
    final result = await engine.openUrl(
      sessionId: 'redirect',
      runId: 1,
      url: Uri.parse('https://source.example/start'),
    );
    expect(
      result.errorType,
      isNull,
      reason: 'A redirect must not report browser_engine_unavailable. $logs',
    );
    expect(result.status, BrowserNavigationStatus.completed);
    expect(result.url, target);
    expect(platform.controller.decisions, [NavigationActionPolicy.ALLOW]);
    expect(platform.view.closes, 0);
  });

  Future<BrowserNavigationResult> open(String url) =>
      engine.openUrl(sessionId: 'redirect', runId: 1, url: Uri.parse(url));

  for (final operation in ['first', 'existing', 'back', 'forward', 'reload']) {
    for (final kind in ['server', 'script']) {
      test('$operation follows a $kind redirect chain', () async {
        BrowserSession? session;
        if (operation != 'first') {
          session = (await open('https://source.example/old')).session;
        }
        platform.controller.serverRedirect = kind == 'server';
        final target = Uri.parse('https://target.example/final');
        platform.controller.hops = [
          Uri.parse('https://middle.example/step'),
          target,
        ];
        final result = await switch (operation) {
          'back' => engine.goBack(session!),
          'forward' => engine.goForward(session!),
          'reload' => engine.reload(session!),
          _ => open('https://source.example/start'),
        };
        expect(result.errorType, isNull);
        expect(result.status, BrowserNavigationStatus.completed);
        expect(result.url, target);
        expect(platform.controller.decisions, [
          NavigationActionPolicy.ALLOW,
          NavigationActionPolicy.ALLOW,
        ]);
        expect(lookups, containsAll(['middle.example', 'target.example']));
      });
    }
  }

  for (final blocked in [
    ('http://127.0.0.1/private', 'blocked_url_host'),
    ('https://private.example/private', 'blocked_url_host'),
    ('file:///private', 'unsupported_url_scheme'),
    ('https://user:pass@public.example/private', 'url_userinfo_not_allowed'),
  ]) {
    for (final operation in [
      'first',
      'existing',
      'back',
      'forward',
      'reload',
    ]) {
      test('$operation blocks redirect ${blocked.$2}: ${blocked.$1}', () async {
        addresses = (host) => [
          InternetAddress(
            host == 'private.example' ? '10.0.0.2' : '93.184.216.34',
          ),
        ];
        BrowserSession? session;
        if (operation != 'first') {
          session = (await open('https://source.example/old')).session;
        }
        final target = Uri.parse(blocked.$1);
        platform.controller.hops = [
          Uri.parse('https://middle.example/step'),
          target,
          Uri.parse('https://never.example/'),
        ];
        final result = await switch (operation) {
          'back' => engine.goBack(session!),
          'forward' => engine.goForward(session!),
          'reload' => engine.reload(session!),
          _ => open('https://source.example/start'),
        };
        expect(result.status, BrowserNavigationStatus.blocked);
        expect(result.errorType, blocked.$2);
        expect(result.url, target);
        expect(lookups, isNot(contains('never.example')));
        expect(
          platform.controller.decisions.last,
          NavigationActionPolicy.CANCEL,
        );
        expect(platform.view.closes, operation == 'first' ? 1 : 0);
      });
    }
  }

  test('final URL is checked even without an override callback', () async {
    platform.controller.finalWithoutOverride = Uri.parse(
      'http://10.0.0.2/final',
    );
    final result = await open('https://source.example/start');
    expect(result.status, BrowserNavigationStatus.blocked);
    expect(result.errorType, 'blocked_url_host');
    expect(platform.view.closes, 1);
  });

  for (final target in [
    'https://script.example/final',
    'http://10.0.0.2/final',
  ]) {
    test(
      'checks same-document redirect during bridge setup: $target',
      () async {
        platform.controller.initialize = () {
          platform.controller.initialize = null;
          platform.controller.history(Uri.parse(target));
        };
        final result = await open('https://source.example/start');
        expect(result.url, Uri.parse(target));
        expect(
          result.errorType,
          target.startsWith('http:') ? 'blocked_url_host' : null,
        );
      },
    );
  }

  test('rechecks a final URL that changes during DNS', () async {
    platform.controller.finalWithoutOverride = Uri.parse(
      'https://final.example/',
    );
    // Change after the load-stop URL's first policy check, in the final read.
    var finalChecks = 0;
    lookupHook = (host) {
      if (host == 'final.example' && ++finalChecks == 2) {
        platform.controller.history(Uri.parse('http://10.0.0.2/late'));
      }
    };
    final result = await open('https://source.example/start');
    expect(result.errorType, 'blocked_url_host');
    expect(result.url, Uri.parse('http://10.0.0.2/late'));
  });

  test('new agent navigation cancels only the old owner', () async {
    await open('https://source.example/old');
    final checking = Completer<void>(), release = Completer<void>();
    lookupHook = (host) async {
      if (host == 'held.example') {
        checking.complete();
        await release.future;
      }
    };
    platform.controller.hops = [Uri.parse('https://held.example/redirect')];
    final old = open('https://source.example/first');
    await checking.future;
    platform.controller.hops = [];
    final next = await open('https://next.example/new');
    release.complete();
    expect(next.isSuccess, isTrue);
    expect(next.url, Uri.parse('https://next.example/new'));
    expect((await old).errorType, 'browser_engine_unavailable');
    expect(platform.controller.decisions.last, NavigationActionPolicy.CANCEL);
    expect(platform.view.closes, 0);
  });

  test('new user navigation cancels first load and releases session', () async {
    final checking = Completer<void>(), release = Completer<void>();
    lookupHook = (host) async {
      if (host == 'held.example') {
        checking.complete();
        await release.future;
      }
    };
    platform.controller.hops = [Uri.parse('https://held.example/redirect')];
    final old = open('https://source.example/start');
    await checking.future;
    final next = Uri.parse('https://next.example/user');
    expect(
      await platform.controller.check(next, gesture: true),
      NavigationActionPolicy.ALLOW,
    );
    platform.controller.hops = [];
    await platform.controller.navigate(next);
    release.complete();
    expect((await old).errorType, 'browser_engine_unavailable');
    expect(platform.controller.decisions.last, NavigationActionPolicy.CANCEL);
    expect(platform.view.closes, 1);
  });

  test('a child-frame policy check does not replace the main load', () async {
    lookupHook = (host) async {
      if (host == 'middle.example') {
        expect(
          await platform.controller.check(
            Uri.parse('https://child.example/'),
            mainFrame: false,
          ),
          NavigationActionPolicy.ALLOW,
        );
      }
    };
    platform.controller.hops = [Uri.parse('https://middle.example/redirect')];
    expect((await open('https://source.example/start')).isSuccess, isTrue);
  });

  test(
    'late old load-start during redirect DNS cannot replace the owner',
    () async {
      var started = false;
      lookupHook = (host) {
        if (host == 'middle.example' && !started) {
          started = true;
          platform.view.params.onLoadStart?.call(
            platform.controller.native,
            WebUri('https://source.example/start'),
          );
        }
      };
      platform.controller.hops = [Uri.parse('https://middle.example/redirect')];
      expect((await open('https://source.example/start')).isSuccess, isTrue);
    },
  );

  test('old load-stop waits for the script redirect document', () async {
    final target = Uri.parse('https://script.example/final');
    platform.controller.initialize = () async {
      platform.controller.initialize = null;
      await platform.controller.navigate(target);
    };
    final result = await open('https://source.example/start');
    expect(result.isSuccess, isTrue);
    expect(result.url, target);
  });

  test('load-stop cannot overtake a blocked redirect check', () async {
    final checking = Completer<void>(), release = Completer<void>();
    lookupHook = (host) async {
      if (host == 'held.example') {
        checking.complete();
        await release.future;
      }
    };
    addresses = (host) => [
      InternetAddress(host == 'held.example' ? '10.0.0.2' : '93.184.216.34'),
    ];
    late Future<NavigationActionPolicy?> policy;
    platform.controller.navigateOverride = (target) async {
      platform.controller.url = target;
      platform.view.params.onLoadStart?.call(
        platform.controller.native,
        WebUri.uri(target),
      );
      policy = platform.controller.check(
        Uri.parse('https://held.example/redirect'),
      );
      await checking.future;
      platform.view.params.onLoadStop?.call(
        platform.controller.native,
        WebUri.uri(target),
      );
    };
    var settled = false;
    final pending = open('https://source.example/start').then((result) {
      settled = true;
      return result;
    });
    await checking.future;
    await Future<void>.delayed(Duration.zero);
    expect(settled, isFalse);
    release.complete();
    expect((await pending).errorType, 'blocked_url_host');
    expect(await policy, NavigationActionPolicy.CANCEL);
  });

  test('close during redirect DNS cancels the exact view', () async {
    final checking = Completer<void>(), release = Completer<void>();
    lookupHook = (host) async {
      if (host == 'held.example') {
        checking.complete();
        await release.future;
      }
    };
    platform.controller.hops = [Uri.parse('https://held.example/redirect')];
    final pending = open('https://source.example/start');
    await checking.future;
    await engine.closeSession('redirect');
    release.complete();
    expect((await pending).status, BrowserNavigationStatus.cancelled);
    expect(platform.controller.decisions.last, NavigationActionPolicy.CANCEL);
    expect(platform.view.closes, 1);
  });

  for (final tool in ['agent_browser_open', 'agent_browser_navigate']) {
    test(
      '$tool exposes final_url and redirected from the real engine',
      () async {
        final database = createTestDatabase();
        final repository = AgentRunRepository(database);
        final permissions = AgentPermissionService(repository);
        final service = AgentBrowserSessionService(engine: engine);
        addTearDown(() async {
          await service.dispose();
          await database.close();
        });
        final run = await repository.createRun(
          query: 'read',
          title: 'redirect',
        );
        String? sessionId;
        if (tool == 'agent_browser_navigate') {
          sessionId = (await service.openUrl(
            runId: run.id,
            url: 'https://source.example/old',
          )).sessionId;
        }
        platform.controller.hops = [Uri.parse('https://target.example/final')];
        final result =
            await AgentBrowserV2Capability(
              tool,
              service,
              repository,
              permissions,
            ).execute(
              AgentCapabilityCall(
                run: run,
                name: tool,
                arguments: {
                  'url': 'https://source.example/start',
                  'session_id': ?sessionId,
                },
                executionScope: AgentCapabilityExecutionScope(
                  runtimeTier: AgentCapabilityTier.agent,
                  advertisedCapabilityNames: {tool},
                ),
              ),
            );
        expect(result.hasError, isFalse);
        expect(result.data['final_url'], 'https://target.example/final');
        expect(result.data['redirected'], isTrue);
      },
    );
  }

  for (final change in ['pushState', 'replaceState', 'hash', 'same-document']) {
    test('history-only agent click completes after $change', () async {
      final target = Uri.parse(
        change == 'hash' || change == 'same-document'
            ? 'https://source.example/old#section'
            : 'https://source.example/next',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'bind') return true;
            if (call.method == 'call') {
              final args = call.arguments as Map;
              if (args['method'] == 'snapshot') {
                return jsonEncode(
                  await platform.controller.evaluateJavascript(
                    source: 'return b.snapshot(',
                  ),
                );
              }
              if (args['method'] == 'act') {
                // Anchor clicks can pass the URL override without loading.
                if (change == 'same-document') {
                  expect(
                    await platform.controller.check(target, gesture: true),
                    NavigationActionPolicy.ALLOW,
                  );
                }
                // History API and fragments still emit no load callbacks.
                platform.controller.history(target);
                return jsonEncode({
                  'ok': true,
                  'code': 'OK',
                  'beforeRev': 1,
                  'afterRev': 2,
                  'url': target.toString(),
                  'navigated': true,
                  'changedRefs': <String>[],
                });
              }
              return true;
            }
            return null;
          });
      final session = (await open('https://source.example/old')).session!;
      await engine.snapshot(session);
      final result = await engine.act(
        session,
        BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
      );
      expect(result.code, BrowserActionCode.ok);
      expect(result.url, target);
    });
  }

  for (final direction in ['back', 'forward']) {
    test('history-only $direction completes without load callbacks', () async {
      final session = (await open('https://source.example/old')).session!;
      platform.controller.navigateOverride = (target) async {
        platform.controller.history(target);
      };
      final result =
          await (direction == 'back'
                  ? engine.goBack(session)
                  : engine.goForward(session))
              .timeout(const Duration(seconds: 2));
      expect(result.status, BrowserNavigationStatus.completed);
      expect(result.url, Uri.parse('https://source.example/$direction'));
    });
  }

  for (final direction in ['back', 'forward']) {
    for (final blocked in [
      ('http://127.0.0.1/private', 'blocked_url_host'),
      ('https://private.example/private', 'blocked_url_host'),
      ('file:///private', 'unsupported_url_scheme'),
      ('https://user:pass@source.example/private', 'url_userinfo_not_allowed'),
    ]) {
      test('history-only $direction checks ${blocked.$1}', () async {
        addresses = (host) => [
          InternetAddress(
            host == 'private.example' ? '10.0.0.2' : '93.184.216.34',
          ),
        ];
        final session = (await open('https://source.example/old')).session!;
        platform.controller.navigateOverride = (_) async {
          platform.controller.history(Uri.parse(blocked.$1));
          // A later allowed history entry must not hide a blocked hop.
          platform.controller.history(Uri.parse('https://source.example/safe'));
        };
        final result =
            await (direction == 'back'
                    ? engine.goBack(session)
                    : engine.goForward(session))
                .timeout(const Duration(seconds: 2));
        expect(result.status, BrowserNavigationStatus.blocked);
        expect(result.errorType, blocked.$2);
        expect(result.url, Uri.parse(blocked.$1));
      });
    }
  }

  test('new agent load cancels a held history-only owner', () async {
    final session = (await open('https://source.example/old')).session!;
    final checking = Completer<void>(), release = Completer<void>();
    var held = false;
    lookupHook = (host) async {
      if (host == 'held.example' && !held) {
        held = true;
        checking.complete();
        await release.future;
      }
    };
    platform.controller.navigateOverride = (_) async {
      platform.controller.history(Uri.parse('https://held.example/history'));
    };
    final old = engine.goBack(session);
    await checking.future;
    platform.controller.navigateOverride = null;
    final next = await open('https://next.example/new');
    release.complete();
    expect(next.status, BrowserNavigationStatus.completed);
    expect(next.url, Uri.parse('https://next.example/new'));
    expect((await old).errorType, 'browser_engine_unavailable');
  });

  for (final blocked in [false, true]) {
    test('native link click checks redirects, blocked=$blocked', () async {
      final nativeCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            if (call.method == 'bind') return true;
            if (call.method == 'call') {
              final args = call.arguments as Map;
              nativeCalls.add(args['method'].toString());
              if (args['method'] == 'snapshot') {
                return jsonEncode(
                  await platform.controller.evaluateJavascript(
                    source: 'return b.snapshot(',
                  ),
                );
              }
              if (args['method'] == 'act') {
                await platform.controller.navigate(
                  Uri.parse('https://source.example/link'),
                );
                return jsonEncode({
                  'ok': true,
                  'code': 'OK',
                  'beforeRev': 1,
                  'afterRev': 2,
                  'url': platform.controller.url.toString(),
                  'navigated': true,
                  'changedRefs': <String>[],
                });
              }
              return true;
            }
            return null;
          });
      final session = (await open('https://source.example/old')).session!;
      expect(engine.pageActionsAvailable(session.id), isTrue);
      platform.controller.hops = [
        Uri.parse(
          blocked ? 'http://10.0.0.2/link' : 'https://target.example/final',
        ),
      ];
      await engine.snapshot(session);
      final action = engine.act(
        session,
        BrowserActionRequest(doc: 'a' * 32, ref: 'e1', action: 'click'),
      );
      if (blocked) {
        final result = await action;
        expect(result.code, BrowserActionCode.timeout);
        expect(result.detail, 'blocked_url_host');
      } else {
        final result = await action;
        expect(result.code, BrowserActionCode.ok, reason: '$nativeCalls $logs');
        expect(result.url, Uri.parse('https://target.example/final'));
      }
      expect(
        platform.controller.decisions.last,
        blocked ? NavigationActionPolicy.CANCEL : NavigationActionPolicy.ALLOW,
      );
    });
  }
}
