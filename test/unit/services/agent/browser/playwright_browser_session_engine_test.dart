// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/browser_host_resolution.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_session_engine.dart';

void main() {
  late PlaywrightBrowserSessionEngine engine;
  late List<_Channel> channels;
  late BrowserHostLookup lookup;
  late bool persistentSignIn;
  late Future<Object?>? initializeReply;
  final url = Uri.parse('https://public.example/start');

  setUp(() {
    channels = [];
    lookup = (_) async => [InternetAddress('93.184.216.34')];
    persistentSignIn = false;
    initializeReply = null;
    engine = PlaywrightBrowserSessionEngine(
      hostLookup: (host) => lookup(host),
      persistentSignIn: () async => persistentSignIn,
      profileDirectory:
          '${Directory.current.path}/.dart_tool/browser-engine-test-profile',
      channelFactory: (authorize) {
        final channel = _Channel(authorize)..initialize = initializeReply;
        channels.add(channel);
        return channel;
      },
    );
  });
  tearDown(() => engine.dispose());

  Future<BrowserSession> open([String id = 'one']) async {
    final result = await engine.openUrl(sessionId: id, runId: 1, url: url);
    expect(result.status, BrowserNavigationStatus.completed);
    return result.session!;
  }

  test('popup receipts do not become sticky tab facts', () async {
    final session = await open();
    channels.single.results['tabsOpen'] = {
      'tabs': [
        {'id': 'parent', 'active': true},
        {'id': 'child', 'active': false},
      ],
      'active_tab_id': 'parent',
      'new_tab_ids': ['child'],
    };
    final result = await engine.tabs(session, action: 'open', url: url);
    expect(result['new_tab_ids'], ['child']);
    channels.single.results['dialogState'] = {'pending': false};
    await engine.pendingDialog(session);
    expect(engine.tabMetadata(session.id)['new_tab_ids'], isEmpty);
  });

  test(
    'an action owns its popup receipt through later reads and errors',
    () async {
      final session = await open();
      channels.single.results['axAct'] = {
        'code': 'OK',
        'beforeRev': 1,
        'afterRev': 2,
        'url': url.toString(),
        'navigated': false,
        'changedRefs': <String>[],
        'new_tab_ids': ['child'],
        'active_tab_id': 'parent',
        'tab_count': 2,
      };
      final outcome = await engine.act(
        session,
        BrowserActionRequest(
          doc: 'a' * 32,
          action: 'scroll',
          direction: 'down',
          amount: 20,
        ),
      );
      expect(outcome.toToolJson()['new_tab_ids'], ['child']);
      channels.single.results['dialogState'] = {'pending': false};
      await engine.pendingDialog(session);
      expect(outcome.toToolJson()['new_tab_ids'], ['child']);
      expect(engine.tabMetadata(session.id)['new_tab_ids'], isEmpty);
      await engine.act(
        session,
        BrowserActionRequest(
          doc: 'a' * 32,
          action: 'scroll',
          direction: 'down',
          amount: 20,
        ),
      );
      channels.single.results['dialogState'] = StateError('read failed');
      await expectLater(engine.pendingDialog(session), throwsStateError);
      expect(engine.tabMetadata(session.id)['new_tab_ids'], isEmpty);
    },
  );

  test('CDP observations use the bounded private driver seam', () async {
    final session = await open();
    channels.single.results['axObservationTarget'] = {'backendNodeId': 7};
    channels.single.results['axObservationCdp'] = {'nodes': <Object?>[]};
    final page = BrowserAxSnapshot.parse({
      'doc': 'a' * 32,
      'rev': 1,
      'url': 'https://public.example/start',
      'title': 'Page',
      'nodes': [
        {
          'ref': 'e1',
          'role': 'button',
          'name': 'Read',
          'tag': 'button',
          'depth': 0,
          'parent': null,
          'view': 'visible',
          'hit': 'clear',
          'actionable': true,
          'mainFrame': true,
        },
      ],
      'frames': <Object?>[],
      'scrollRoots': <Object?>[],
      'text': 'Page',
      'truncated': false,
      'offset': 0,
      'viewport': {
        'w': 900,
        'h': 700,
        'dpr': 1,
        'scrollX': 0,
        'scrollY': 0,
        'scrollHeight': 700,
      },
    }, sessionId: session.id);
    final result = await engine.cdpObservations(session, page);
    expect(result.doc, page.doc);
    expect(
      channels.single.calls
          .where((call) => call.$1 == 'axObservationTarget')
          .single
          .$2,
      {'doc': page.doc, 'ref': 'e1'},
    );
    expect(
      channels.single.calls.where((call) => call.$1 == 'axObservationCdp'),
      isNotEmpty,
    );
  });

  test('sessions own separate channels and existing page bridge', () async {
    final one = await open();
    await open('two');
    expect(channels, hasLength(2));
    final initialization = channels.first.calls.first.$2;
    expect(initialization['bridgeSource'], contains('Object.freeze'));
    expect(
      initialization['bridgeName'],
      isNot(channels.last.calls.first.$2['bridgeName']),
    );
    await engine.closeSession(one.id);
    expect(channels.first.closed, isTrue);
    expect(channels.last.closed, isFalse);
  });

  test('Linux channel forwards live navigation without a command', () async {
    final session = await open();
    final event = engine.liveNavigations.first;
    channels.single.navigationEvents.add(
      const PlaywrightLiveNavigation(
        url: 'https://public.example/next?secret=value',
        title: 'Next',
        canGoBack: true,
        canGoForward: false,
      ),
    );
    final navigation = await event;
    expect(navigation.sessionId, session.id);
    expect(navigation.url.path, '/next');
    expect(navigation.canGoBack, isTrue);
  });

  test(
    'held browser open reports a typed failure at the product bound',
    () async {
      // The fake owns no profile. Avoid filesystem work before initialization.
      persistentSignIn = true;
      final initialize = Completer<Object?>();
      initializeReply = initialize.future;
      final service = AgentBrowserSessionService(engine: engine);
      _HeldOpenTimer? deadline;
      final pending = runZoned(
        () => service.openUrl(runId: 1, url: url.toString()),
        zoneSpecification: ZoneSpecification(
          createTimer: (_, parent, zone, duration, callback) {
            if (duration != service.defaultTimeout) {
              return parent.createTimer(zone, duration, callback);
            }
            final timer = _HeldOpenTimer(zone.bindCallback(callback));
            expect(deadline, isNull);
            deadline = timer;
            return timer;
          },
        ),
      );
      try {
        await Future<void>(() {});
        expect(channels.single.initializationEntered.isCompleted, isTrue);
        expect(deadline?.isActive, isTrue);
        expect(channels.single.closed, isFalse);
        deadline!.elapse();
        await Future<void>(() {});
        expect(channels.single.closed, isTrue);
        initialize.complete({'ready': true});

        final opened = await pending;
        expect(opened.status, BrowserNavigationStatus.timedOut);
        expect(
          opened.errorType,
          const BrowserSessionException.timedOut().errorType,
        );
        expect(opened.timedOut, isTrue);
        expect(channels.single.calls.map((call) => call.$1), ['initialize']);
        expect(
          () => expect(
            opened.status,
            BrowserNavigationStatus.completed,
            reason: 'reply',
          ),
          throwsA(
            isA<TestFailure>().having(
              (error) => error.message,
              'message',
              contains('reply'),
            ),
          ),
        );
      } finally {
        if (!initialize.isCompleted) initialize.complete({'ready': true});
        await service.dispose();
      }
    },
  );

  test(
    'the service publishes takeover navigation before the click ACK',
    () async {
      persistentSignIn = true;
      final service = AgentBrowserSessionService(engine: engine);
      addTearDown(service.dispose);
      final opened = await service.openUrl(runId: 1, url: url.toString());
      expect(opened.isSuccess, isTrue);
      final sessionId = opened.sessionId;
      final channel = channels.single;
      channel.results['dialogState'] = {'pending': false};
      await engine.attachLive(sessionId);
      await service.requestTakeover(sessionId, 'test');

      final updates = <AgentBrowserLiveState>[];
      final live = service
          .watchLive(sessionId)
          .where((state) => state.url?.path == '/next')
          .listen(updates.add);
      final ack = Completer<Object?>();
      channel.results['user_click'] = ack.future;
      var clickSettled = false;
      final click = service
          .linuxController(sessionId)!
          .userClick(40, 30)
          .whenComplete(() => clickSettled = true);
      try {
        await Future<void>(() {});
        expect(
          channel.calls.where((call) => call.$1 == 'user_click').single.$2,
          {'x': 40.0, 'y': 30.0},
        );
        channel.navigationEvents.add(
          const PlaywrightLiveNavigation(
            url: 'https://public.example/next?secret=value',
            title: 'Next page',
            canGoBack: true,
            canGoForward: false,
          ),
        );
        // The broadcast stream and its service listeners deliver on microtasks.
        await Future<void>(() {});
        expect(clickSettled, isFalse);
        final beforeAck = updates.toList();
        ack.complete({'clicked': true});
        await click;
        expect(beforeAck, isNotEmpty, reason: 'navigation');
        expect(beforeAck.last.inTakeover, isTrue);
        expect(beforeAck.last.url?.path, '/next');
        expect(beforeAck.last.url?.query, isEmpty);
        expect(beforeAck.last.title, 'Next page');
        expect(service.liveStateFor(1)?.url, beforeAck.last.url);
        expect(service.liveStateFor(1)?.title, beforeAck.last.title);
      } finally {
        if (!ack.isCompleted) ack.complete({'clicked': true});
        try {
          await click;
        } finally {
          await live.cancel();
        }
      }
    },
  );

  test(
    'page redirects can change public hosts and all resources recheck DNS',
    () async {
      await open();
      final authorize = channels.single.authorize;
      expect(
        await authorize('https://other.example/', navigation: true),
        isNull,
      );
      expect(
        await authorize('https://other.example/image', navigation: false),
        isNull,
      );
      expect(
        await authorize('http://127.0.0.1/image', navigation: false),
        isNotNull,
      );
      lookup = (_) async => [InternetAddress('127.0.0.1')];
      expect(
        await authorize(url.toString(), navigation: true),
        'blocked_url_host',
      );
      expect(
        await authorize('https://other.example/image', navigation: false),
        'blocked_url_host',
      );
      expect(
        await authorize('wss://other.example/socket', navigation: false),
        'blocked_url_host',
      );
    },
  );

  test(
    'unresolved and mixed DNS answers fail closed before browser startup',
    () async {
      for (final addresses in [
        <InternetAddress>[],
        [InternetAddress('93.184.216.34'), InternetAddress('10.0.0.1')],
      ]) {
        lookup = (_) async => addresses;
        final result = await engine.openUrl(
          sessionId: 'bad',
          runId: 1,
          url: url,
        );
        expect(result.status, BrowserNavigationStatus.blocked);
        expect(channels.last.calls, isEmpty);
        expect(channels.last.closed, isTrue);
      }
    },
  );

  test('cancel during DNS never starts a late browser', () async {
    final dns = Completer<List<InternetAddress>>();
    lookup = (_) => dns.future;
    final pending = engine.openUrl(sessionId: 'one', runId: 1, url: url);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final closing = engine.closeSession('one');
    dns.complete([InternetAddress('93.184.216.34')]);
    await closing;
    final result = await pending;
    expect(result.status, BrowserNavigationStatus.blocked);
    expect(channels.single.calls, isEmpty);
    expect(channels.single.closed, isTrue);
  });

  test('cancel before settings load never starts a browser', () async {
    final pending = engine.openUrl(sessionId: 'one', runId: 1, url: url);
    final refused = expectLater(
      pending,
      throwsA(isA<BrowserSessionException>()),
    );
    await engine.closeSession('one');
    await refused;
    expect(channels, isEmpty);
  });

  test(
    'close joins held settings without deleting the existing profile',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'held-linux-profile.',
      );
      final sentinel = File('${profile.path}/existing-cookie-store');
      await sentinel.writeAsString('synthetic retained profile');
      final entered = Completer<void>(), release = Completer<bool>();
      engine = PlaywrightBrowserSessionEngine(
        hostLookup: (host) => lookup(host),
        profileDirectory: profile.path,
        persistentSignIn: () {
          entered.complete();
          return release.future;
        },
        channelFactory: (authorize) {
          final channel = _Channel(authorize);
          channels.add(channel);
          return channel;
        },
      );
      final pending = engine.openUrl(sessionId: 'held', runId: 1, url: url);
      final refused = expectLater(
        pending,
        throwsA(isA<BrowserSessionException>()),
      );
      await entered.future;
      var closed = false;
      final closing = engine.closeSession('held').then((_) {
        closed = true;
      });
      try {
        await Future<void>.delayed(Duration.zero);
        final closedBeforeSettingsSettled = closed;
        release.complete(false);
        await refused;
        await closing;
        expect(
          await sentinel.exists(),
          isTrue,
          reason: 'a cancelled preference callback may never delete a profile',
        );
        expect(closedBeforeSettingsSettled, isFalse);
        expect(channels, isEmpty);
      } finally {
        if (!release.isCompleted) release.complete(false);
        await refused;
        await closing;
        if (await profile.exists()) await profile.delete(recursive: true);
      }
    },
  );

  test('failed close retains the exact channel for trusted retry', () async {
    final session = await open();
    final channel = channels.single;
    channel.closeFailure = StateError('synthetic close refusal');
    try {
      await expectLater(engine.closeSession(session.id), throwsStateError);
      expect(channel.closeAttempts, 1);
      await expectLater(
        engine.attachLive(session.id),
        throwsA(isA<BrowserSessionException>()),
      );
      channel.closeFailure = null;
      await engine.closeSession(session.id);
      expect(
        channel.closeAttempts,
        2,
        reason: 'retry must close the retained old channel',
      );
      expect(channel.closed, isTrue);
    } finally {
      channel.closeFailure = null;
      await engine.closeSession(session.id);
    }
  });

  test(
    'reconstructed facade recovers only the exact failed persistent owner',
    () async {
      engine = PlaywrightBrowserSessionEngine(
        persistentSignIn: () async => true,
        profileDirectory:
            '${Directory.current.path}/.dart_tool/reconstructed-browser-profile',
        hostLookup: (host) => lookup(host),
        channelFactory: (authorize) {
          final channel = _Channel(authorize);
          channels.add(channel);
          return channel;
        },
      );
      await open('old-profile-owner');
      final retired = engine;
      final channel = channels.single;
      channel.closeFailure = StateError('synthetic old native close refusal');
      await expectLater(retired.dispose(), throwsStateError);
      final replacementChannels = <_Channel>[];
      engine = PlaywrightBrowserSessionEngine(
        persistentSignIn: () async => true,
        profileDirectory:
            '${Directory.current.path}/.dart_tool/reconstructed-browser-profile',
        hostLookup: (host) => lookup(host),
        channelFactory: (authorize) {
          final channel = _Channel(authorize);
          replacementChannels.add(channel);
          return channel;
        },
      );
      try {
        await expectLater(
          engine.openUrl(sessionId: 'new-owner', runId: 2, url: url),
          throwsA(isA<BrowserSessionException>()),
        );
        expect(replacementChannels, isEmpty);
        await expectLater(engine.dispose(), throwsStateError);
        expect(channel.closeAttempts, 2);
        channel.closeFailure = null;
        await engine.dispose();
        expect(channel.closeAttempts, 3);
        expect(channel.closed, isTrue);
      } finally {
        channel.closeFailure = null;
        await engine.dispose();
        await retired.dispose();
      }
    },
  );

  test(
    'trusted facade cleanup never delegates another facade active profile',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'active-linux-profile.',
      );
      final sentinel = File('${profile.path}/existing-cookie-store');
      await sentinel.writeAsString('synthetic retained profile');
      engine = PlaywrightBrowserSessionEngine(
        persistentSignIn: () async => true,
        profileDirectory: profile.path,
        hostLookup: (host) => lookup(host),
        channelFactory: (authorize) {
          final channel = _Channel(authorize);
          channels.add(channel);
          return channel;
        },
      );
      await open('active-profile-owner');
      final active = engine;
      final other = PlaywrightBrowserSessionEngine(
        profileDirectory: profile.path,
      );
      try {
        await expectLater(
          other.forgetAllData(),
          throwsA(isA<BrowserSessionException>()),
        );
        await other.dispose();
        expect(channels.single.closeAttempts, 0);
        expect(await sentinel.exists(), isTrue);
        await active.attachLive('active-profile-owner');
      } finally {
        await active.dispose();
        await other.dispose();
        await profile.delete(recursive: true);
      }
    },
  );

  test(
    'refused setup admission preserves an existing nonpersistent profile',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'refused-linux-profile.',
      );
      final sentinel = File('${profile.path}/existing-cookie-store');
      await sentinel.writeAsString('synthetic retained profile');
      engine = PlaywrightBrowserSessionEngine(
        persistentSignIn: () async => false,
        profileDirectory: profile.path,
        hostLookup: (host) => lookup(host),
        channelFactory: (authorize) {
          final channel = _PreparedChannel(authorize, () async {
            throw const BrowserSessionException(
              status: BrowserNavigationStatus.failed,
              errorType: 'browser_engine_unavailable',
            );
          });
          channels.add(channel);
          return channel;
        },
      );
      try {
        await expectLater(
          engine.openUrl(sessionId: 'refused', runId: 1, url: url),
          throwsA(isA<BrowserSessionException>()),
        );
        expect(await sentinel.exists(), isTrue);
        expect(channels.single.calls, isEmpty);
        expect(channels.single.closed, isTrue);
      } finally {
        await engine.dispose();
        await profile.delete(recursive: true);
      }
    },
  );

  test(
    'close joins held setup admission before any profile deletion',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'held-setup-profile.',
      );
      final sentinel = File('${profile.path}/existing-cookie-store');
      await sentinel.writeAsString('synthetic retained profile');
      final entered = Completer<void>(), release = Completer<void>();
      engine = PlaywrightBrowserSessionEngine(
        persistentSignIn: () async => false,
        profileDirectory: profile.path,
        hostLookup: (host) => lookup(host),
        channelFactory: (authorize) {
          final channel = _PreparedChannel(authorize, () {
            entered.complete();
            return release.future;
          });
          channels.add(channel);
          return channel;
        },
      );
      final pending = expectLater(
        engine.openUrl(sessionId: 'held-setup', runId: 1, url: url),
        throwsA(isA<BrowserSessionException>()),
      );
      await entered.future;
      var closed = false;
      final closing = engine.closeSession('held-setup').then((_) {
        closed = true;
      });
      try {
        await Future<void>.delayed(Duration.zero);
        expect(closed, isFalse);
        expect(await sentinel.exists(), isTrue);
        release.complete();
        await pending;
        await closing;
        expect(await sentinel.exists(), isTrue);
        expect(channels.single.calls, isEmpty);
      } finally {
        if (!release.isCompleted) release.complete();
        await pending;
        await closing;
        await profile.delete(recursive: true);
      }
    },
  );

  test(
    'four held starts own admission before a fifth preference callback',
    () async {
      final entered = Completer<void>(), release = Completer<bool>();
      var callbacks = 0;
      engine = PlaywrightBrowserSessionEngine(
        persistentSignIn: () {
          if (++callbacks == 4) entered.complete();
          return release.future;
        },
        profileDirectory:
            '${Directory.current.path}/.dart_tool/held-start-profile',
        channelFactory: (authorize) {
          final channel = _Channel(authorize);
          channels.add(channel);
          return channel;
        },
      );
      final starts = [
        for (var i = 0; i < 4; i++)
          engine.openUrl(sessionId: 'held-$i', runId: 1, url: url),
      ];
      final failures = [
        for (final start in starts)
          expectLater(start, throwsA(isA<BrowserSessionException>())),
      ];
      await entered.future;
      final fifth = engine.openUrl(sessionId: 'fifth', runId: 1, url: url);
      final fifthFailure = expectLater(
        fifth,
        throwsA(isA<BrowserSessionException>()),
      );
      try {
        await Future<void>.delayed(Duration.zero);
        final callbackCount = callbacks;
        final retiring = engine.dispose();
        release.complete(true);
        await Future.wait([...failures, fifthFailure]);
        await retiring;
        expect(
          callbackCount,
          4,
          reason:
              'the fifth physical owner is refused before asynchronous setup',
        );
        expect(channels, isEmpty);
      } finally {
        if (!release.isCompleted) release.complete(true);
        await Future.wait([...failures, fifthFailure]);
      }
    },
  );

  test('cancel during initialization prevents queued navigation', () async {
    final dns = Completer<List<InternetAddress>>();
    lookup = (_) => dns.future;
    final pending = engine.openUrl(sessionId: 'one', runId: 1, url: url);
    final cancelled = expectLater(
      pending,
      completion(
        isA<BrowserNavigationResult>().having(
          (result) => result.status,
          'status',
          BrowserNavigationStatus.cancelled,
        ),
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final initialized = Completer<Object?>();
    channels.single.initialize = initialized.future;
    dns.complete([InternetAddress('93.184.216.34')]);
    await channels.single.initializationEntered.future;
    final closing = engine.closeSession('one');
    initialized.complete({'ready': true});
    await closing;
    await cancelled;
    expect(channels.single.calls.map((call) => call.$1), ['initialize']);
  });

  test('failed first navigation closes an unrecorded session', () async {
    final dns = Completer<List<InternetAddress>>();
    lookup = (_) => dns.future;
    final pending = engine.openUrl(sessionId: 'one', runId: 1, url: url);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    channels.single.navigationError = const BrowserSessionException(
      status: BrowserNavigationStatus.blocked,
      errorType: 'blocked_url_host',
    );
    dns.complete([InternetAddress('93.184.216.34')]);
    expect((await pending).status, BrowserNavigationStatus.blocked);
    expect(channels.single.closed, isTrue);
  });

  test(
    'form parser drops sensitive values and engine rejects password drafts',
    () async {
      final session = await open();
      channels.single.results['forms'] =
          '{"fields":[{"id":"password", "kind":"input", "type":"password", "hasValue":true, "value":"synthetic-secret"}]}';
      final forms = await engine.inspectForms(session, maxFields: 20);
      expect(forms.fields.single.currentValue, isNull);
      expect(forms.fields.single.currentValueRedacted, isTrue);
      final now = DateTime.now().toUtc();
      final draft = BrowserActionDraft(
        id: 'draft',
        sessionId: session.id,
        kind: BrowserActionKind.fillDraft,
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 1)),
        fieldValues: const {'password': 'synthetic-secret'},
        fieldSensitivity: const {
          'password': BrowserFormFieldSensitivity.credential,
        },
      );
      final result = await engine.applyFillDraft(session, draft);
      expect(result.errorType, 'blocked_field_value');
      expect(channels.single.calls.where((call) => call.$1 == 'fill'), isEmpty);
    },
  );

  test('follow link can reach another public host', () async {
    final session = await open();
    channels.single.results['linkHref'] =
        '{"ok":true,"href":"https://other.example/"}';
    expect(
      (await engine.followLink(session, elementId: 'link')).status,
      BrowserNavigationStatus.completed,
    );
    expect(
      channels.single.calls.where((call) => call.$1 == 'navigate'),
      hasLength(2),
    );
  });

  test(
    'approved submit sends body digest and returns payload change',
    () async {
      final session = await open();
      channels.single.results['submitPayload'] =
          '{"ok":true,"url":"https://public.example/received",'
          '"method":"post","enctype":"application/x-www-form-urlencoded",'
          '"fields":[["csrf","hidden-test-123"]],"sensitive":[]}';
      final inspected = await engine.inspectSubmit(session, 'send');
      expect(inspected!.fields, [
        ['csrf', 'hidden-test-123'],
      ]);
      final now = DateTime.now().toUtc();
      final draft = BrowserActionDraft(
        id: 'submit',
        sessionId: session.id,
        kind: BrowserActionKind.submitDraft,
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 1)),
        targetElementId: 'send',
      );
      const approved = BrowserApprovedSubmit(
        url: 'https://public.example/received',
        method: 'post',
        enctype: 'application/x-www-form-urlencoded',
        digest:
            '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
      );
      channels.single.activationError = const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_submit_payload_changed',
      );
      final result = await engine.executeApprovedSubmitDraft(
        session,
        draft,
        approved,
      );
      expect(result.errorType, 'browser_submit_payload_changed');
      final activation = channels.single.calls.last;
      expect(activation.$1, 'activate');
      expect(
        (activation.$2['approvedSubmit'] as Map)['digest'],
        approved.digest,
      );
    },
  );

  test('a disposed engine rejects future sessions', () async {
    await engine.dispose();
    await expectLater(
      engine.openUrl(sessionId: 'one', runId: 1, url: url),
      throwsA(isA<BrowserSessionException>()),
    );
    expect(channels, isEmpty);
  });
}

final class _HeldOpenTimer implements Timer {
  _HeldOpenTimer(this._callback);

  void Function()? _callback;

  @override
  bool get isActive => _callback != null;

  @override
  int tick = 0;

  @override
  void cancel() => _callback = null;

  void elapse() {
    final callback = _callback!;
    cancel();
    tick = 1;
    callback();
  }
}

class _Channel
    implements PlaywrightBrowserChannel, PlaywrightBrowserEventChannel {
  _Channel(this.authorize);
  final BrowserRequestAuthorization authorize;
  final calls = <(String, Map<String, Object?>)>[];
  final results = <String, Object?>{};
  Future<Object?>? initialize;
  final initializationEntered = Completer<void>();
  BrowserSessionException? navigationError;
  BrowserSessionException? activationError;
  bool closed = false;
  int closeAttempts = 0;
  Object? closeFailure;
  final navigationEvents =
      StreamController<PlaywrightLiveNavigation>.broadcast();

  @override
  Stream<PlaywrightLiveNavigation> get liveNavigations =>
      navigationEvents.stream;

  @override
  Future<Object?> request(
    String method, [
    Map<String, Object?> params = const {},
  ]) async {
    calls.add((method, params));
    if (method == 'initialize') {
      if (!initializationEntered.isCompleted) initializationEntered.complete();
      return initialize ?? Future.value({'ready': true});
    }
    if (method == 'navigate') {
      if (navigationError case final error?) {
        throw error;
      }
      return {'url': params['url'], 'hasBack': false, 'hasForward': false};
    }
    if (method == 'activate') {
      if (activationError case final error?) throw error;
    }
    final value = results[method];
    if (value is Error) throw value;
    return value;
  }

  @override
  Future<void> close() async {
    closeAttempts++;
    if (closeFailure case final error?) throw error;
    closed = true;
    await navigationEvents.close();
  }
}

class _PreparedChannel extends _Channel implements PlaywrightPreparedChannel {
  _PreparedChannel(super.authorize, this.preparation);
  final Future<void> Function() preparation;

  @override
  Future<void> prepare() => preparation();
}
