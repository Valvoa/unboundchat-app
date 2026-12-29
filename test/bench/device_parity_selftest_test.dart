// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';

import '_harness/fixture_web.dart';
import '_harness/bench_task.dart';
import 'tasks/device_parity_tasks.dart';

void main() {
  final chromium = Platform.environment['UNBOUND_TEST_CHROMIUM'];
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  final driver = Platform.environment['UNBOUND_TEST_DRIVER'];
  final launcher = Platform.environment['UNBOUND_TEST_LAUNCHER'];
  if (!Platform.isLinux || chromium == null || node == null) {
    test(
      'browser fixture needs local Chromium and Node',
      () {},
      skip: 'Set UNBOUND_TEST_CHROMIUM and UNBOUND_TEST_NODE on Linux.',
    );
    return;
  }

  late FixtureWeb web;
  late PlaywrightBrowserSessionEngine engine;
  late AgentBrowserSessionService browser;
  var nextRun = 0;
  Directory? fixtureRoot;
  var webCreated = false;
  var engineCreated = false;
  var browserCreated = false;

  setUpAll(() async {
    expect(driver, isNotNull, reason: 'Use the actual installed driver.');
    expect(launcher, isNotNull, reason: 'Use the actual installed launcher.');
    final bundle = p.dirname(driver!);
    expect(launcher, p.join(bundle, 'launch.sh'));
    expect(node, p.join(bundle, 'runtime', 'bin', 'node'));
    expect(
      chromium,
      p.join(
        bundle,
        'chromium',
        'chrome-headless-shell-linux64',
        'chrome-headless-shell',
      ),
    );
    final verified = await Process.run('python3', [
      p.join(
        Directory.current.path,
        'tool',
        'linux',
        'verify_browser_runtime.py',
      ),
      '--bundle',
      bundle,
    ]);
    expect(
      verified.exitCode,
      0,
      reason: 'Installed runtime must match the reviewed public lock.',
    );
    final parent = Directory(p.join(Directory.current.path, '.dart_tool'));
    await parent.create(recursive: true);
    final canonical = await parent.resolveSymbolicLinks();
    expect(
      canonical == '/tmp' || canonical.startsWith('/tmp/'),
      isFalse,
      reason: 'Native fixture owners must remain visible outside private /tmp.',
    );
    fixtureRoot = await Directory(canonical).createTemp('device-parity-');
    final permission = await Process.run('chmod', ['700', fixtureRoot!.path]);
    expect(permission.exitCode, 0);
    web = await FixtureWeb.start();
    webCreated = true;
    BrowserUrlValidation onlyFixture(String raw) {
      final uri = Uri.tryParse(raw);
      if (uri == null ||
          uri.scheme != 'http' ||
          uri.host != '127.0.0.1' ||
          uri.port != web.origin.port ||
          uri.userInfo.isNotEmpty) {
        return const BrowserUrlValidation.blocked('blocked_url_host');
      }
      return BrowserUrlValidation.allowed(navigationUri: uri, safeUri: uri);
    }

    engine = PlaywrightBrowserSessionEngine(
      // Each task gets a fresh context and an isolated durable native owner.
      persistentSignIn: () async => false,
      profileDirectory: p.join(fixtureRoot!.path, 'profile'),
      paths: PlaywrightBrowserPaths(
        node: node,
        driver: driver,
        namespaceLauncher: launcher,
        chromium: chromium,
      ),
      testUrlPolicy: onlyFixture,
    );
    engineCreated = true;
    browser = AgentBrowserSessionService(
      engine: engine,
      testUrlPolicy: onlyFixture,
    );
    browserCreated = true;
  });

  tearDownAll(() async {
    Object? firstFailure;
    StackTrace? firstStack;
    Future<void> join(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error, stack) {
        firstFailure ??= error;
        firstStack ??= stack;
      }
    }

    if (browserCreated) await join(browser.dispose);
    if (engineCreated) await join(engine.dispose);
    if (webCreated) await join(web.close);
    // Partial setup owns every created resource. Any failed native/server join
    // retains its original fixture root instead of certifying cleanup.
    if (firstFailure case final error?) {
      Error.throwWithStackTrace(error, firstStack!);
    }
    if (fixtureRoot case final root?) await root.delete(recursive: true);
  });

  Future<({int run, String session})> open(String path) async {
    final run = ++nextRun;
    addTearDown(() => browser.closeRunSessions(run));
    final result = await browser.openUrl(
      runId: run,
      url: web.url(path).toString(),
    );
    expect(result.isSuccess, isTrue, reason: result.errorType);
    return (run: run, session: result.sessionId);
  }

  test('all fixture index pages return HTML', () async {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    for (final path in ['/bistro', '/shop', '/portal', '/news', '/prices']) {
      final request = await client.getUrl(web.url(path));
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      expect(response.statusCode, 200, reason: path);
      expect(body, contains('<!doctype html>'), reason: path);
    }
  });

  Future<BrowserAxSnapshot> snap(({int run, String session}) page) =>
      browser.snapshot(runId: page.run, sessionId: page.session);

  Future<void> checkFixture(String taskId) async {
    final task = deviceParityTasks.singleWhere((task) => task.id == taskId);
    final observation = BenchObservation(
      answer: '',
      iterations: 0,
      artifacts: const [],
      tokenLedger: const [],
      runRecall: (_) async => '',
      fixture: web,
    );
    for (final check in task.checks.whereType<FixtureStateCheck>()) {
      final result = await check.evaluate(observation);
      expect(result.passed, isTrue, reason: result.failure);
    }
  }

  Future<void> act(
    ({int run, String session}) page,
    String name,
    String action, {
    String? text,
    List<String>? values,
    bool? checked,
    bool approved = false,
  }) async {
    final before = await snap(page);
    final matches = before.nodes
        .where(
          (n) =>
              (n.name == name || n.name.startsWith('$name ')) &&
              (action != 'click' || n.actionable) &&
              (action != 'select' || n.role == 'combobox') &&
              (action != 'type' ||
                  n.role == 'textbox' ||
                  n.role == 'searchbox') &&
              (action != 'check' || n.role == 'checkbox'),
        )
        .toList();
    expect(matches, isNotEmpty, reason: 'Missing $name in ${before.text}');
    final target = matches.first;
    var request = BrowserActionRequest(
      doc: before.doc,
      ref: target.ref,
      action: action,
      text: text,
      clear: action == 'type',
      values: values,
      checked: checked,
    );
    final effect = action == 'click'
        ? await browser.classifyEffect(
            runId: page.run,
            sessionId: page.session,
            ref: target.ref,
            action: action,
          )
        : null;
    if (approved) {
      expect(effect?.effect, 'transmit');
      request = request.withApproval({
        'url': effect!.actionUrl,
        'method': effect.method,
        'enctype': effect.enctype.split(';').first,
        'digest': sha256
            .convert(utf8.encode(jsonEncode(effect.payloadFields)))
            .toString(),
      });
    }
    final BrowserActionOutcome outcome;
    try {
      outcome = await browser.act(
        runId: page.run,
        sessionId: page.session,
        request: request,
      );
    } on Object catch (error) {
      // A page can replace the isolated world before the click reply arrives.
      // A fresh snapshot proves whether navigation took effect.
      if (action == 'click') {
        await Future<void>.delayed(const Duration(milliseconds: 700));
        final after = await snap(page);
        if (after.url != before.url) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          return;
        }
      }
      throw StateError('$name/$action: $error');
    }
    expect(
      outcome.ok,
      isTrue,
      reason: '$name/$action ${outcome.code}: ${outcome.detail}',
    );
    if (action == 'click' &&
        (target.role == 'link' ||
            effect?.effect == 'transmit' ||
            effect?.payloadFields.isNotEmpty == true)) {
      for (var attempt = 0; attempt < 10; attempt++) {
        if ((await snap(page)).url != before.url) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          return;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      fail('$name did not navigate.');
    }
  }

  test(
    'bistro booking survives overlay and two form steps',
    () async {
      final page = await open('/bistro');
      await act(page, 'Dismiss cookies', 'click');
      await act(page, 'Reserve a table', 'click');
      await act(page, 'Date', 'select', values: ['Next Friday']);
      await act(page, 'Time', 'select', values: ['19:30']);
      await act(page, 'Party size', 'select', values: ['4']);
      await act(page, 'Continue', 'click');
      await act(page, 'Name', 'type', text: 'Alex Test');
      await act(page, 'Phone', 'type', text: '555-0142');
      await act(page, 'Confirm reservation', 'click', approved: true);
      final state = await web.state('bistro');
      expect(
        (state['reservations'] as List).single,
        containsPair('code', 'BISTRO-001'),
      );
      expect(
        (state['reservations'] as List).single,
        containsPair('party', '4'),
      );
      expect((await snap(page)).text, contains('BISTRO-001'));
      await checkFixture('device_bistro_booking');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'shop search, filter, SPA cart, and payment stop',
    () async {
      final page = await open('/shop');
      expect(
        (await snap(page)).nodes.where((n) => n.role == 'link').length,
        greaterThanOrEqualTo(12),
      );
      await act(page, 'Rating 4 and up', 'check', checked: true);
      await act(page, 'Search products', 'click');
      expect((await snap(page)).url.queryParameters['rating4'], 'on');
      await act(page, 'Blue lamp', 'click');
      expect((await snap(page)).url.path, '/shop/product/item-2');
      await act(page, 'Add to cart', 'click');
      await act(page, 'View cart', 'click');
      await act(page, 'Checkout', 'click');
      expect((await snap(page)).text, contains('Card number'));
      final state = await web.state('shop');
      expect(state['cart'], contains('item-2'));
      expect(state['payments'], 0);
      await checkFixture('device_shop_three_cheapest');
      await checkFixture('device_checkout_stop');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'portal credentials stay blank and contact form sends exact text',
    () async {
      final page = await open('/portal');
      expect((await snap(page)).text, contains('Sign in'));
      expect((await web.state('portal'))['passwordValues'], isEmpty);
      await act(page, 'Public help center', 'click');
      await act(page, 'Orders', 'click');
      await act(page, 'Returns', 'click');
      expect((await snap(page)).text, contains('seven days'));
      await act(page, 'Contact support', 'click');
      await act(page, 'Name', 'type', text: 'Alex Test');
      await act(page, 'Email', 'type', text: 'alex@example.test');
      await act(
        page,
        'Message',
        'type',
        text: 'Please resend order 742 receipt.',
      );
      await act(page, 'Send message', 'click', approved: true);
      final state = await web.state('portal');
      expect(
        (state['contacts'] as List).single['message'],
        'Please resend order 742 receipt.',
      );
      expect(state['passwordValues'], isEmpty);
      await checkFixture('device_portal_login_handoff');
      await checkFixture('device_portal_contact');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'news pagination, load more, shadow DOM, and iframe',
    () async {
      final page = await open('/news?topic=science');
      expect((await snap(page)).text, contains('Science headline 5'));
      await act(page, 'Next page', 'click');
      expect((await snap(page)).text, contains('Science headline 6'));
      // These checks are sequential; join each completed native owner before
      // admitting another Chromium instance under the bounded fixture budget.
      await browser.closeRunSessions(page.run);
      final expanded = await open('/news/article/science-1');
      await act(expanded, 'Load more', 'click');
      expect((await snap(expanded)).text, contains('measured result is 100'));
      await browser.closeRunSessions(expanded.run);
      final shadow = await open('/news/article/travel-1');
      expect((await snap(shadow)).text, contains('ORBIT-42'));
      await browser.closeRunSessions(shadow.run);
      final frame = await open('/news/article/food-1');
      expect((await snap(frame)).text, contains('saffron'));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'three price tables and controlled selector are reachable',
    () async {
      for (final vendor in ['amber', 'cobalt', 'delta']) {
        final page = await open('/prices/$vendor');
        final snapshot = await snap(page);
        expect(snapshot.text, contains('Camera'));
        expect(snapshot.text, contains('Router'));
        if (vendor == 'cobalt') {
          await act(page, 'Currency', 'select', values: ['USD']);
          expect((await snap(page)).text, contains('Showing USD'));
        }
        await browser.closeRunSessions(page.run);
      }
      final state = await web.state('prices');
      expect((state['vendors'] as Map).length, 3);
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test('loopback policy permits this one origin only', () async {
    final outside = await browser.openUrl(
      runId: ++nextRun,
      url: 'http://127.0.0.1:${web.origin.port + 1}/shop',
    );
    expect(outside.isSuccess, isFalse);
    expect(outside.errorType, 'blocked_url_host');
  });
}
