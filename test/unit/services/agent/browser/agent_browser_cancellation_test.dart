// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/browser/browser_page_extras.dart';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_snapshot.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';

void main() {
  test('Stop returns when native close hangs and retains close debt', () async {
    final engine = _HeldEngine()..holdOpen = true;
    final service = AgentBrowserSessionService(
      engine: engine,
      cleanupTimeout: const Duration(milliseconds: 50),
    );
    final stop = Completer<void>();
    final pending = service.openUrl(
      runId: 1,
      url: 'https://example.com',
      cancellationSignal: stop.future,
    );
    await engine.started.future;
    stop.complete();
    await engine.closeStarted.future;
    try {
      final result = await pending.timeout(const Duration(seconds: 3));
      expect(result.status, BrowserNavigationStatus.cancelled);
      expect(
        service.ownsCloseSession(runId: 1, sessionId: result.sessionId),
        isTrue,
      );
      expect(service.sessionsForRun(1), isEmpty);
    } finally {
      engine.openGate.complete(engine.result);
      engine.closeGate.complete();
      await service.dispose();
    }
  });

  test(
    'cancel held open awaits actual owned close and fences late result',
    () async {
      final engine = _HeldEngine()..holdOpen = true;
      final service = AgentBrowserSessionService(engine: engine);
      final stop = Completer<void>();
      var returned = false;
      final pending = service
          .openUrl(
            runId: 1,
            url: 'https://example.com',
            cancellationSignal: stop.future,
          )
          .then((r) {
            returned = true;
            return r;
          });
      await engine.started.future;
      stop.complete();
      await engine.closeStarted.future;
      await Future<void>.delayed(Duration.zero);
      expect(returned, isFalse);
      expect(service.sessionsForRun(1), isEmpty);
      engine.openGate.complete(engine.result);
      await Future<void>.delayed(Duration.zero);
      expect(
        returned,
        isFalse,
        reason: 'A late engine result cannot release held cleanup',
      );
      engine.closeGate.complete();
      expect((await pending).status, BrowserNavigationStatus.cancelled);
      expect(service.sessionsForRun(1), isEmpty);
      await service.dispose();
    },
  );

  test('late cancellation after success keeps reused session alive', () async {
    final engine = _HeldEngine();
    final service = AgentBrowserSessionService(engine: engine);
    final oldStop = Completer<void>();
    final opened = await service.openUrl(
      runId: 1,
      url: 'https://example.com',
      cancellationSignal: oldStop.future,
    );
    final reused = await service.openUrl(
      runId: 1,
      sessionId: opened.sessionId,
      url: 'https://example.com/next',
    );
    expect(reused.isSuccess, isTrue);
    oldStop.complete();
    await Future<void>.delayed(Duration.zero);
    expect(engine.closeCalls, 0);
    expect(service.sessionsForRun(1), hasLength(1));
    engine.closeGate.complete();
    await service.dispose();
  });

  test(
    'cancelled annotations never start later screenshot even after late completion',
    () async {
      final engine = _HeldEngine();
      final service = AgentBrowserSessionService(engine: engine);
      final opened = await service.openUrl(
        runId: 1,
        url: 'https://example.com',
      );
      final stop = Completer<void>();
      final result = service.annotatedScreenshot(
        runId: 1,
        sessionId: opened.sessionId,
        cancellationSignal: stop.future,
      );
      final cancelled = expectLater(
        result,
        throwsA(isA<BrowserSessionException>()),
      );
      await engine.annotationsStarted.future;
      stop.complete();
      await engine.closeStarted.future;
      engine.annotationsGate.complete([]);
      await Future<void>.delayed(Duration.zero);
      expect(engine.screenshotCalls, 0);
      engine.closeGate.complete();
      await cancelled;
      await service.dispose();
    },
  );

  test(
    'annotations timeout awaits owner close and prevents late screenshot stage',
    () async {
      final engine = _HeldEngine();
      final service = AgentBrowserSessionService(
        engine: engine,
        defaultTimeout: const Duration(milliseconds: 10),
      );
      final opened = await service.openUrl(
        runId: 1,
        url: 'https://example.com',
      );
      var returned = false;
      final result = service
          .annotatedScreenshot(runId: 1, sessionId: opened.sessionId)
          .whenComplete(() => returned = true);
      final timedOut = expectLater(
        result,
        throwsA(
          isA<BrowserSessionException>().having(
            (e) => e.status,
            'status',
            BrowserNavigationStatus.timedOut,
          ),
        ),
      );
      await engine.annotationsStarted.future;
      await engine.closeStarted.future;
      engine.annotationsGate.complete([]);
      await Future<void>.delayed(Duration.zero);
      expect(returned, isFalse);
      expect(engine.screenshotCalls, 0);
      engine.closeGate.complete();
      await timedOut;
      await service.dispose();
    },
  );

  test(
    'held action cancellation owns close and exposes cleanup failure',
    () async {
      final engine = _HeldEngine();
      final service = AgentBrowserSessionService(engine: engine);
      final opened = await service.openUrl(
        runId: 1,
        url: 'https://example.com',
      );
      final stop = Completer<void>();
      final action = service.act(
        runId: 1,
        sessionId: opened.sessionId,
        request: const BrowserActionRequest(
          doc: 'doc',
          action: 'click',
          ref: 'r',
        ),
        cancellationSignal: stop.future,
      );
      final failure = expectLater(action, throwsA(isA<StateError>()));
      await engine.actionStarted.future;
      stop.complete();
      await engine.closeStarted.future;
      engine.closeGate.completeError(StateError('controlled cleanup failure'));
      await failure;
      expect(engine.closeCalls, 1);
      expect(service.sessionsForRun(1), isEmpty);
      // The failed close remains an owned tombstone, never a released session.
      final rejected = await service.openUrl(
        runId: 1,
        sessionId: opened.sessionId,
        url: 'https://example.com/next',
      );
      expect(rejected.isSuccess, isFalse);
    },
  );
}

class _HeldEngine
    implements
        BrowserSessionEngine,
        BrowserAxSessionEngine,
        BrowserExtrasSessionEngine {
  final started = Completer<void>();
  final closeStarted = Completer<void>();
  final actionStarted = Completer<void>();
  final annotationsStarted = Completer<void>();
  final annotationsGate = Completer<List<BrowserAnnotationBox>>();
  int screenshotCalls = 0;
  final openGate = Completer<BrowserNavigationResult>();
  final closeGate = Completer<void>();
  final actionGate = Completer<BrowserActionOutcome>();
  bool holdOpen = false;
  int closeCalls = 0;
  late BrowserNavigationResult result;

  @override
  Future<BrowserNavigationResult> openUrl({
    required String sessionId,
    required int runId,
    required Uri url,
  }) async {
    result = BrowserNavigationResult.completed(
      session: BrowserSession.create(
        id: sessionId,
        runId: runId,
        currentUrl: url,
        now: DateTime.utc(2026),
      ),
    );
    if (!started.isCompleted) started.complete();
    return holdOpen ? openGate.future : result;
  }

  @override
  Future<BrowserActionOutcome> act(
    BrowserSession session,
    BrowserActionRequest request,
  ) {
    actionStarted.complete();
    return actionGate.future;
  }

  @override
  Future<void> closeSession(String sessionId) {
    closeCalls++;
    if (!closeStarted.isCompleted) closeStarted.complete();
    return closeGate.future;
  }

  @override
  Future<List<BrowserAnnotationBox>> annotations(BrowserSession session) {
    annotationsStarted.complete();
    return annotationsGate.future;
  }

  @override
  Future<BrowserImageBytes?> screenshotBytes(
    BrowserSession session, {
    int maxWidth = 1280,
  }) async {
    screenshotCalls++;
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
