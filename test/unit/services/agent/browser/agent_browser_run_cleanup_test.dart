// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/core/database/tables.dart';

import '../../../../helpers/test_database.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

class _LockedEngine extends Fake implements BrowserSessionEngine {
  String? active;
  final heldViews = <String>{};
  Uri? finalUrl;
  Completer<BrowserNavigationResult>? openGate;
  final openStarted = Completer<void>();
  BrowserNavigationResult? lastResult;
  Completer<void>? closeGate;
  bool failClose = false;
  bool refuseOpen = false;
  bool failOpen = false;
  bool allowParallel = false;
  int openCalls = 0;
  int closeCalls = 0;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    openCalls++;
    if (failOpen) throw StateError('controlled startup failure');
    if (refuseOpen ||
        (!allowParallel && active != null && active != sessionId)) {
      return BrowserNavigationResult.failed(
        sessionId: sessionId,
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_session_busy',
      );
    }
    active = sessionId;
    heldViews.add(sessionId);
    final result = BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: finalUrl ?? url,
        now: DateTime.utc(2026),
      ),
    );
    lastResult = result;
    if (!openStarted.isCompleted) openStarted.complete();
    return openGate == null ? result : openGate!.future;
  }

  @override
  Future<void> closeSession(String sessionId) async {
    closeCalls++;
    if (!heldViews.contains(sessionId)) return;
    if (failClose) throw StateError('controlled close failure');
    await closeGate?.future;
    heldViews.remove(sessionId);
    if (active == sessionId) active = null;
  }
}

void main() {
  AgentBrowserSessionService service(_LockedEngine engine) =>
      AgentBrowserSessionService(
        engine: engine,
        cleanupTimeout: const Duration(milliseconds: 20),
      );

  for (final exit in ['cancel', 'error', 'timeout']) {
    test(
      'mid-navigation $exit closes its view and lets a fresh chat open',
      () async {
        final gate = Completer<BrowserNavigationResult>();
        final engine = _LockedEngine()..openGate = gate;
        final browser = service(engine);
        final stop = Completer<void>();
        final opening = browser.openUrl(
          runId: 1,
          url: 'https://example.com',
          timeout: const Duration(milliseconds: 30),
          cancellationSignal: stop.future,
        );
        await engine.openStarted.future;
        final first = engine.lastResult!;
        if (exit == 'error') {
          final error = expectLater(opening, throwsStateError);
          gate.completeError(StateError('controlled navigation failure'));
          await error;
        } else {
          if (exit == 'cancel') stop.complete();
          final result = await opening;
          expect(
            result.status,
            exit == 'cancel'
                ? BrowserNavigationStatus.cancelled
                : BrowserNavigationStatus.timedOut,
          );
          gate.complete(first);
        }
        expect(browser.sessionsForRun(1), isEmpty);
        expect(engine.active, isNull);
        engine.openGate = null;
        expect(
          (await browser.openUrl(
            runId: 2,
            url: 'https://example.com',
          )).isSuccess,
          isTrue,
        );
        await browser.dispose();
      },
    );
  }

  test(
    'only a proven terminal run can be reclaimed before fresh open',
    () async {
      var dead = false;
      final engine = _LockedEngine();
      final browser = AgentBrowserSessionService(
        engine: engine,
        runIsTerminal: (runId) async => runId == 1 && dead,
        cleanupTimeout: const Duration(milliseconds: 20),
      );
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.com')).errorType,
        'browser_session_busy',
      );
      expect(engine.active, first.sessionId);
      dead = true;
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.com')).isSuccess,
        isTrue,
      );
      expect(browser.sessionsForRun(1), isEmpty);
      await browser.dispose();
    },
  );

  test('unknown run status never releases a live native lock', () async {
    final engine = _LockedEngine();
    final browser = AgentBrowserSessionService(
      engine: engine,
      runIsTerminal: (_) => Completer<bool>().future,
      cleanupTimeout: const Duration(milliseconds: 20),
    );
    final first = await browser.openUrl(runId: 1, url: 'https://example.com');
    expect(
      (await browser.openUrl(runId: 2, url: 'https://example.com')).errorType,
      'browser_session_busy',
    );
    expect(engine.active, first.sessionId);
    await browser.dispose();
  });

  test('open rejected after final URL check keeps no owner record', () async {
    final engine = _LockedEngine()..finalUrl = Uri.parse('http://127.0.0.1');
    final browser = service(engine);
    final result = await browser.openUrl(runId: 1, url: 'https://example.com');
    try {
      expect(result.status, BrowserNavigationStatus.blocked);
      expect(
        browser.ownsCloseSession(runId: 1, sessionId: result.sessionId),
        isFalse,
      );
      expect(engine.active, isNull);
    } finally {
      await browser.dispose();
    }
  });

  test('40 refused opens keep no owner records', () async {
    final engine = _LockedEngine()..refuseOpen = true;
    final browser = service(engine);
    for (var i = 0; i < 40; i++) {
      final result = await browser.openUrl(
        runId: i + 1,
        url: 'https://example.com',
      );
      expect(result.isSuccess, isFalse);
      expect(
        browser.ownsCloseSession(runId: i + 1, sessionId: result.sessionId),
        isFalse,
      );
    }
    expect(engine.openCalls, 40);
    engine.refuseOpen = false;
    expect(
      (await browser.openUrl(runId: 41, url: 'https://example.com')).isSuccess,
      isTrue,
    );
    await browser.dispose();
  });

  test('40 thrown opens keep no owner records', () async {
    final engine = _LockedEngine()..failOpen = true;
    final browser = service(engine);
    for (var i = 0; i < 40; i++) {
      await expectLater(
        browser.openUrl(runId: i + 1, url: 'https://example.com'),
        throwsStateError,
      );
    }
    expect(engine.openCalls, 40);
    engine.failOpen = false;
    expect(
      (await browser.openUrl(runId: 41, url: 'https://example.com')).isSuccess,
      isTrue,
    );
    await browser.dispose();
  });

  test(
    'hung turn close stays owned and next open joins it before admission',
    () async {
      final engine = _LockedEngine()..closeGate = Completer<void>();
      final browser = service(engine);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.closeRunSessionsBounded(1);
      expect(
        browser.ownsCloseSession(runId: 1, sessionId: first.sessionId),
        isTrue,
      );
      expect(browser.sessionsForRun(1), isEmpty);
      final refused = await browser.openUrl(
        runId: 2,
        url: 'https://example.com',
      );
      expect(refused.errorType, 'browser_session_busy');
      expect(
        engine.active,
        first.sessionId,
        reason: 'The engine must keep its native lock while close is unknown',
      );
      engine.closeGate!.complete();
      final next = await browser.openUrl(runId: 2, url: 'https://example.com');
      expect(next.isSuccess, isTrue);
      expect(
        browser.ownsCloseSession(runId: 1, sessionId: first.sessionId),
        isFalse,
      );
      await browser.dispose();
    },
  );

  test(
    'next open retries a failed exact close without stealing a live owner',
    () async {
      final engine = _LockedEngine();
      final browser = service(engine);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      final busy = await browser.openUrl(runId: 2, url: 'https://example.com');
      expect(busy.errorType, 'browser_session_busy');
      expect(engine.active, first.sessionId);
      engine.failClose = true;
      await browser.closeRunSessionsBounded(1);
      expect(
        browser.ownsCloseSession(runId: 1, sessionId: first.sessionId),
        isTrue,
      );
      engine.failClose = false;
      final next = await browser.openUrl(runId: 2, url: 'https://example.com');
      expect(next.isSuccess, isTrue);
      expect(engine.active, next.sessionId);
      await browser.dispose();
    },
  );

  test(
    'takeover stays live at turn end and is reclaimed after user returns',
    () async {
      final engine = _LockedEngine();
      final browser = service(engine);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'login');
      await browser.closeRunSessionsBounded(1);
      expect(browser.sessionsForRun(1), hasLength(1));
      expect(engine.active, first.sessionId);
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.com')).errorType,
        'browser_session_busy',
      );
      expect(
        (await browser.userNavigate(
          first.sessionId,
          AgentBrowserUserNavigation.open,
          url: 'https://example.com/user',
        )).isSuccess,
        isTrue,
      );
      await browser.endTakeover(first.sessionId);
      expect(
        engine.active,
        isNull,
        reason: 'Handback must close the dead run now',
      );
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.com')).isSuccess,
        isTrue,
      );
      await browser.dispose();
    },
  );

  test(
    'attached takeover with recent navigation survives idle reclaim',
    () async {
      var now = DateTime.utc(2026);
      final engine = _LockedEngine();
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
      );
      addTearDown(browser.dispose);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'login');
      await browser.closeRunSessionsBounded(1);
      final listener = browser.watchLive(first.sessionId).listen((_) {});
      addTearDown(listener.cancel);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(minutes: 9));
      await browser.userNavigate(
        first.sessionId,
        AgentBrowserUserNavigation.open,
        url: 'https://example.com/login',
      );
      now = now.add(const Duration(minutes: 11));
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.org')).errorType,
        'browser_session_busy',
      );
      expect(engine.active, first.sessionId);
    },
  );

  group('live takeover lifetime', () {
    late DateTime now;
    late _LockedEngine engine;
    late AgentBrowserSessionService browser;
    late String sessionId;
    late StreamSubscription<AgentBrowserLiveState> listener;

    setUp(() async {
      now = DateTime.utc(2026);
      engine = _LockedEngine();
      browser = AgentBrowserSessionService(engine: engine, now: () => now);
      sessionId = (await browser.openUrl(
        runId: 1,
        url: 'https://example.com',
      )).sessionId;
      await browser.requestTakeover(sessionId, 'login');
      listener = browser.watchLive(sessionId).listen((_) {});
      await Future<void>.delayed(Duration.zero);
    });

    tearDown(() async {
      await listener.cancel();
      await browser.dispose();
    });

    Future<void> sweep() async {
      await browser.openUrl(runId: 2, url: 'https://example.org');
    }

    for (final terminal in [false, true]) {
      test('attached takeover idle bound, turnEnded=$terminal', () async {
        if (terminal) await browser.closeRunSessionsBounded(1);
        now = now.add(const Duration(minutes: 59));
        await sweep();
        expect(engine.active, sessionId);
        now = now.add(const Duration(minutes: 1));
        await sweep();
        expect(browser.sessionsForRun(1), isEmpty);
        expect(engine.active, isNot(sessionId));
      });
    }

    test('turn end does not extend an attached idle bound', () async {
      now = now.add(const Duration(minutes: 59));
      await browser.closeRunSessionsBounded(1);
      now = now.add(const Duration(minutes: 1));
      await sweep();
      expect(browser.sessionsForRun(1), isEmpty);
    });

    test('last listener closing starts a fresh ten-minute clock', () async {
      await browser.closeRunSessionsBounded(1);
      now = now.add(const Duration(minutes: 40));
      await listener.cancel();
      now = now.add(const Duration(minutes: 9));
      await sweep();
      expect(engine.active, sessionId);
      now = now.add(const Duration(minutes: 1));
      await sweep();
      expect(browser.sessionsForRun(1), isEmpty);
    });

    test('one viewer closing does not end another viewer lease', () async {
      await browser.closeRunSessionsBounded(1);
      final second = browser.watchLive(sessionId).listen((_) {});
      addTearDown(second.cancel);
      await Future<void>.delayed(Duration.zero);
      now = now.add(const Duration(minutes: 40));
      await second.cancel();
      now = now.add(const Duration(minutes: 19));
      await sweep();
      expect(engine.active, sessionId);
      now = now.add(const Duration(minutes: 1));
      await sweep();
      expect(browser.sessionsForRun(1), isEmpty);
    });

    test('an unlistened stream does not extend the ten-minute grace', () async {
      await browser.closeRunSessionsBounded(1);
      await listener.cancel();
      browser.watchLive(sessionId);
      now = now.add(const Duration(minutes: 10));
      await sweep();
      expect(browser.sessionsForRun(1), isEmpty);
    });

    test('input restarts the attached takeover long clock', () async {
      await browser.closeRunSessionsBounded(1);
      now = now.add(const Duration(minutes: 59));
      browser.recordTakeoverActivity(sessionId);
      now = now.add(const Duration(minutes: 59));
      await sweep();
      expect(engine.active, sessionId);
      now = now.add(const Duration(minutes: 1));
      await sweep();
      expect(browser.sessionsForRun(1), isEmpty);
    });

    test(
      'handback closes an ended run despite the attached listener',
      () async {
        await browser.closeRunSessionsBounded(1);
        now = now.add(const Duration(minutes: 20));
        await browser.endTakeover(sessionId);
        expect(browser.sessionsForRun(1), isEmpty);
        expect(engine.active, isNull);
      },
    );

    test('another takeover after handback starts a fresh clock', () async {
      now = now.add(const Duration(minutes: 59));
      await browser.endTakeover(sessionId);
      expect(engine.active, sessionId);
      await browser.requestTakeover(sessionId, 'login');
      now = now.add(const Duration(minutes: 59));
      await sweep();
      expect(engine.active, sessionId);
      now = now.add(const Duration(minutes: 1));
      await sweep();
      expect(browser.sessionsForRun(1), isEmpty);
    });

    test('Stop closes a terminal run despite listener and input', () async {
      browser.recordTakeoverActivity(sessionId);
      await browser.closeRunSessionsBounded(1, preserveTakeover: false);
      expect(browser.sessionsForRun(1), isEmpty);
      expect(engine.active, isNull);
    });

    test(
      'terminal run closes with an attached viewer after handback',
      () async {
        await browser.endTakeover(sessionId);
        await browser.closeRunSessionsBounded(1);
        expect(browser.sessionsForRun(1), isEmpty);
        expect(engine.active, isNull);
      },
    );
  });

  for (final status in [
    AgentRunStatus.completed,
    AgentRunStatus.failed,
    AgentRunStatus.cancelled,
  ]) {
    for (final turnCleanup in [false, true]) {
      test('watched takeover outlives its $status run until the idle bound, '
          'cleanup=$turnCleanup', () async {
        var now = DateTime.utc(2026);
        final db = createTestDatabase();
        addTearDown(db.close);
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(query: 'test', title: 'test');
        await runs.updateRun(id: run.id, status: AgentRunStatus.running);
        final engine = _LockedEngine();
        final browser = AgentBrowserSessionService(
          engine: engine,
          now: () => now,
          runIsTerminal: (id) => browserRunIsTerminal(runs, id),
        );
        addTearDown(browser.dispose);
        final first = await browser.openUrl(
          runId: run.id,
          url: 'https://example.com',
        );
        await browser.requestTakeover(first.sessionId, 'login');
        final listener = browser.watchLive(first.sessionId).listen((_) {});
        addTearDown(listener.cancel);
        await Future<void>.delayed(Duration.zero);
        now = now.add(const Duration(minutes: 9));
        browser.recordTakeoverActivity(first.sessionId);
        await runs.updateRun(id: run.id, status: status);
        if (turnCleanup) {
          await browser.closeRunSessionsBounded(run.id);
        } else {
          await browser.openUrl(runId: 999, url: 'https://example.org');
        }
        // The user may still be signing in or reading after the run ended.
        expect(browser.sessionsForRun(run.id), isNotEmpty);
        now = now.add(const Duration(minutes: 60));
        await browser.openUrl(runId: 998, url: 'https://example.net');
        expect(browser.sessionsForRun(run.id), isEmpty);
        expect(engine.heldViews, isNot(contains(first.sessionId)));
      });
    }
  }

  test('failed terminal probe preserves a bounded attached takeover', () async {
    var now = DateTime.utc(2026);
    final engine = _LockedEngine();
    final browser = AgentBrowserSessionService(
      engine: engine,
      now: () => now,
      runIsTerminal: (_) async => throw StateError('controlled probe failure'),
    );
    addTearDown(browser.dispose);
    final first = await browser.openUrl(runId: 1, url: 'https://example.com');
    await browser.requestTakeover(first.sessionId, 'login');
    final listener = browser.watchLive(first.sessionId).listen((_) {});
    addTearDown(listener.cancel);
    await Future<void>.delayed(Duration.zero);
    await browser.closeRunSessionsBounded(1);
    now = now.add(const Duration(minutes: 59));
    await browser.openUrl(runId: 2, url: 'https://example.org');
    expect(engine.active, first.sessionId);
    now = now.add(const Duration(minutes: 1));
    await browser.openUrl(runId: 2, url: 'https://example.org');
    expect(browser.sessionsForRun(1), isEmpty);
  });

  test('dead takeover is reclaimed after ten idle minutes', () async {
    var now = DateTime.utc(2026);
    final engine = _LockedEngine();
    final browser = AgentBrowserSessionService(
      engine: engine,
      now: () => now,
      cleanupTimeout: const Duration(milliseconds: 20),
    );
    final first = await browser.openUrl(runId: 1, url: 'https://example.com');
    await browser.requestTakeover(first.sessionId, 'login');
    await browser.closeRunSessionsBounded(1);
    now = now.add(const Duration(minutes: 9));
    expect(
      (await browser.openUrl(runId: 2, url: 'https://example.com')).errorType,
      'browser_session_busy',
    );
    await browser.userNavigate(
      first.sessionId,
      AgentBrowserUserNavigation.open,
      url: 'https://example.com/user',
    );
    now = now.add(const Duration(minutes: 9));
    expect(
      (await browser.openUrl(runId: 2, url: 'https://example.com')).errorType,
      'browser_session_busy',
      reason: 'User navigation refreshes idle time',
    );
    now = now.add(const Duration(minutes: 2));
    expect(
      (await browser.openUrl(runId: 2, url: 'https://example.com')).isSuccess,
      isTrue,
    );
    await browser.dispose();
  });

  test(
    'a paused takeover is not reclaimed even after ten idle minutes',
    () async {
      var now = DateTime.utc(2026);
      final engine = _LockedEngine();
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
        runIsTerminal: (_) async => false,
        cleanupTimeout: const Duration(milliseconds: 20),
      );
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'login');
      now = now.add(const Duration(hours: 1));
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.com')).errorType,
        'browser_session_busy',
      );
      expect(engine.active, first.sessionId);
      await browser.dispose();
    },
  );

  test(
    'external terminal probe reclaims a takeover without an idle grace',
    () async {
      var now = DateTime.utc(2026);
      var dead = false;
      final engine = _LockedEngine();
      final browser = AgentBrowserSessionService(
        engine: engine,
        now: () => now,
        runIsTerminal: (_) async => dead,
        cleanupTimeout: const Duration(milliseconds: 20),
      );
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      await browser.requestTakeover(first.sessionId, 'login');
      now = now.add(const Duration(hours: 1));
      dead = true;
      expect(
        (await browser.openUrl(runId: 2, url: 'https://example.com')).isSuccess,
        isTrue,
      );
      expect(browser.sessionsForRun(1), isEmpty);
      await browser.dispose();
    },
  );

  test('handback probes terminal runs outside the chat facade', () async {
    final engine = _LockedEngine();
    var dead = false;
    final browser = AgentBrowserSessionService(
      engine: engine,
      runIsTerminal: (_) async => dead,
      cleanupTimeout: const Duration(milliseconds: 20),
    );
    final first = await browser.openUrl(runId: 1, url: 'https://example.com');
    await browser.requestTakeover(first.sessionId, 'login');
    dead = true;
    await browser.endTakeover(first.sessionId);
    expect(engine.active, isNull);
    await browser.dispose();
  });

  test(
    'parallel engine admits a fresh view despite permanent dead close failure',
    () async {
      final engine = _LockedEngine()..allowParallel = true;
      final browser = service(engine);
      final first = await browser.openUrl(runId: 1, url: 'https://example.com');
      engine.failClose = true;
      await browser.closeRunSessionsBounded(1);
      expect(
        browser.ownsCloseSession(runId: 1, sessionId: first.sessionId),
        isTrue,
      );
      final next = await browser.openUrl(runId: 2, url: 'https://example.com');
      expect(next.isSuccess, isTrue);
      expect(
        browser.ownsCloseSession(runId: 1, sessionId: first.sessionId),
        isTrue,
      );
      engine.failClose = false;
      await browser.dispose();
    },
  );

  test(
    'production probe sees active, terminal and hard-deleted run rows',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await runs.createRun(query: 'test', title: 'test');
      expect(await browserRunIsTerminal(runs, run.id), isFalse);
      await runs.updateRun(id: run.id, status: AgentRunStatus.running);
      expect(await browserRunIsTerminal(runs, run.id), isFalse);
      for (final status in [
        AgentRunStatus.completed,
        AgentRunStatus.failed,
        AgentRunStatus.cancelled,
      ]) {
        await runs.updateRun(id: run.id, status: status);
        expect(await browserRunIsTerminal(runs, run.id), isTrue);
      }
      final engine = _LockedEngine();
      final browser = AgentBrowserSessionService(
        engine: engine,
        runIsTerminal: (id) => browserRunIsTerminal(runs, id),
        cleanupTimeout: const Duration(milliseconds: 50),
      );
      addTearDown(browser.dispose);
      await browser.openUrl(runId: run.id, url: 'https://example.com');
      await (db.delete(
        db.agentRuns,
      )..where((row) => row.id.equals(run.id))).go();
      await expectLater(runs.getRun(run.id), throwsStateError);
      expect(await browserRunIsTerminal(runs, run.id), isTrue);
      expect(
        (await browser.openUrl(
          runId: 999,
          url: 'https://example.com',
        )).isSuccess,
        isTrue,
        reason: 'A missing row grants exact-view reclaim',
      );
    },
  );

  test('production probe DB error keeps an existing owner alive', () async {
    final db = createTestDatabase();
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(query: 'test', title: 'test');
    final engine = _LockedEngine();
    final browser = AgentBrowserSessionService(
      engine: engine,
      runIsTerminal: (id) => browserRunIsTerminal(runs, id),
      cleanupTimeout: const Duration(milliseconds: 50),
    );
    addTearDown(browser.dispose);
    final first = await browser.openUrl(
      runId: run.id,
      url: 'https://example.com',
    );
    await db.close();
    await expectLater(browserRunIsTerminal(runs, run.id), throwsA(anything));
    expect(
      (await browser.openUrl(runId: 999, url: 'https://example.com')).errorType,
      'browser_session_busy',
    );
    expect(engine.active, first.sessionId);
  });

  test('explicit Stop closes even a takeover session', () async {
    final engine = _LockedEngine();
    final browser = service(engine);
    final first = await browser.openUrl(runId: 1, url: 'https://example.com');
    await browser.requestTakeover(first.sessionId, 'login');
    await browser.closeRunSessionsBounded(1, preserveTakeover: false);
    expect(browser.sessionsForRun(1), isEmpty);
    expect(engine.active, isNull);
    await browser.dispose();
  });
}
