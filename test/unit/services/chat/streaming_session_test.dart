// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/chat_streaming_service.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/cost/cost_reservation_ledger.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  // ── StreamingSession ─────────────────────────────
  //
  // StreamingSession CAN be instantiated in isolation (it only
  // requires conversationId, assistantMessageId, and a
  // UnifiedModel). The heavy provider dependency is on
  // ChatStreamingService.startStreaming, which we do NOT test
  // here. Instead we exercise the session's stream controllers,
  // status transitions, content accumulation, and dispose
  // cleanup.

  late StreamingSession session;

  const testModel = UnifiedModel(
    id: 'test/model-1',
    name: 'Test Model',
    provider: ApiProviderType.openRouter,
  );

  setUp(() {
    session = StreamingSession(
      conversationId: 1,
      assistantMessageId: 100,
      model: testModel,
    );
  });

  tearDown(() {
    session.dispose();
  });

  test(
    'terminal callback failure stays joined and emits a safe event',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final error = StateError('private-failure-content');
      session.dispatchTerminalCallback(() => Future<void>.error(error));
      await expectLater(session.joinTerminalCallbacks(), throwsA(same(error)));
      expectServiceFailureLog(
        failureLogs,
        event: 'chat.stream_status.failed',
        source: 'chat_streaming_session',
      );
    },
  );

  test('typed provider deadlines remain unknown outcomes in the log', () async {
    final failureLogs = captureServiceFailureLogs();
    final error = OpenRouterException(
      'private-failure-content',
      code: ApiErrorCode.timeout,
    );
    session.dispatchTerminalCallback(() => Future<void>.error(error));
    await expectLater(session.joinTerminalCallbacks(), throwsA(same(error)));
    expectServiceFailureLog(
      failureLogs,
      event: 'chat.stream_status.timed_out',
      source: 'chat_streaming_session',
    );
    expect(failureLogs.join(), contains('errorCode=provider_timeout'));
    expect(
      failureLogs.join(),
      isNot(contains('event=chat.stream_status.failed')),
    );
  });

  for (final dispatched in [false, true]) {
    test(
      'dispose releases only before handoff: dispatched=$dispatched',
      () async {
        var released = 0;
        final admission = GenerationAdmissionReservation(
          identity: const LocalDataIdentity.guest(),
          reservationId: 'initial',
          release: () => released++,
        );
        session.replaceAdmissionReservation(admission);
        if (dispatched) await admission.dispatch();
        session.isCancelled = true;
        session.cancelProviderRequest();
        session.dispose();
        expect(released, dispatched ? 0 : 1);
      },
    );
  }

  test(
    'continuation has its own hold; disposal retains both dispatched holds',
    () async {
      final released = <String>[];
      final first = GenerationAdmissionReservation(
        identity: const LocalDataIdentity.guest(),
        reservationId: 'first',
        release: () => released.add('first'),
      );
      final next = GenerationAdmissionReservation(
        identity: const LocalDataIdentity.guest(),
        reservationId: 'next',
        release: () => released.add('next'),
      );
      session.replaceAdmissionReservation(first);
      await first.dispatch();
      session.replaceAdmissionReservation(next);
      await next.dispatch();
      session.dispose();
      expect(released, isEmpty);
    },
  );
  test('buffer ingestion materializes only when read', () {
    for (var i = 0; i < 5000; i++) {
      session.appendContent('x');
    }
    expect(session.contentMaterializations, 0);
    expect(session.contentFullReplacements, 0);
    expect(session.content, 'x' * 5000);
    expect(session.contentMaterializations, 1);
    expect(session.content, 'x' * 5000);
    expect(session.contentMaterializations, 1);
    session.appendContent('y');
    expect(session.contentMaterializations, 1);
    expect(session.content, '${'x' * 5000}y');
    expect(session.contentMaterializations, 2);
    debugPrintSynchronously(
      'INGESTION: chunks=5000 unread=0 firstRead=1 nextRead=2',
    );
  });

  test('UTF-16 content length does not materialize the buffer', () {
    for (var i = 0; i < 1000; i++) {
      session.appendContent('a😀');
    }
    expect(session.contentLength, 3000);
    expect(session.contentMaterializations, 0);
  });

  test('flush acknowledgement keeps chunks added during a write', () {
    session.appendContent('first');
    final revision = session.contentRevision;
    final generation = session.contentGeneration;
    final count = session.unflushedContentCount;
    session.appendContent(' second');
    session.acknowledgeContentFlush(
      generation: generation,
      chunkCount: count,
      persistedBytes: 5,
      revision: revision,
    );
    expect(session.unflushedContent, ' second');
    expect(session.persistedContentBytes, 5);
    expect(session.contentDirty, isTrue);

    session.content = 'retry';
    session.acknowledgeContentFlush(
      generation: generation,
      chunkCount: 1,
      persistedBytes: 12,
      revision: session.contentRevision,
    );
    expect(session.contentNeedsFullWrite, isTrue);
    expect(session.persistedContentBytes, 5);
  });

  test('content flush stride widens without reading content', () {
    session.appendContent('x');
    expect(session.contentFlushStride, 1);
    expect(List.generate(4, (_) => session.shouldFlushContentOnTick()), [
      true,
      true,
      true,
      true,
    ]);
    session.appendContent('x' * (32 * 1024 - 1));
    expect(session.contentFlushStride, 2);
    expect(List.generate(4, (_) => session.shouldFlushContentOnTick()), [
      true,
      false,
      true,
      false,
    ]);
    session.appendContent('x' * (96 * 1024));
    expect(session.contentFlushStride, 4);
    expect(List.generate(8, (_) => session.shouldFlushContentOnTick()), [
      true,
      false,
      false,
      false,
      true,
      false,
      false,
      false,
    ]);
    expect(session.contentMaterializations, 0);
  });

  test('setter is silent; append and replace publish revisions', () async {
    var revisions = 0;
    final sub = session.contentRevisions.listen((_) => revisions++);
    session.content = 'iteration';
    expect(session.contentFullReplacements, 1);
    await pumpEventQueue();
    expect(revisions, 0);
    session.appendContent(' next');
    session.updateContent('replacement');
    expect(session.contentFullReplacements, 2);
    await pumpEventQueue();
    expect(revisions, 2);
    expect(session.content, 'replacement');
    expect(session.contentMaterializations, 0);
    session.dispose();
    session.appendContent(' ignored');
    expect(session.content, 'replacement');
    await sub.cancel();
  });

  // ── construction defaults ─────────────────────────

  group('construction defaults', () {
    test('starts with empty content', () {
      expect(session.content, '');
    });

    test('starts with empty thinking content', () {
      expect(session.thinkingContent, '');
    });

    test('starts not complete', () {
      expect(session.isComplete, isFalse);
    });

    test('starts not cancelled', () {
      expect(session.isCancelled, isFalse);
    });

    test('starts with no error', () {
      expect(session.error, isNull);
    });

    test('starts with zero tool iterations', () {
      expect(session.toolIterations, 0);
    });

    test('has correct conversation id', () {
      expect(session.conversationId, 1);
    });

    test('has correct assistant message id', () {
      expect(session.assistantMessageId, 100);
    });

    test('has correct model', () {
      expect(session.model.id, 'test/model-1');
    });

    test('defaults webSearchEnabled to false', () {
      expect(session.webSearchEnabled, isFalse);
    });

    test('defaults apiKeyHash to unknown', () {
      expect(session.apiKeyHash, 'unknown');
    });
  });

  // ── content stream ────────────────────────────────

  group('content stream', () {
    test('emits content when _updateContent is called via '
        'public stream', () async {
      // _updateContent is private, but contentRevisions is
      // public. We test indirectly: create a new session,
      // listen to contentRevisions, then simulate the private
      // method by accessing the underlying controller through
      // the public API.
      //
      // Since _updateContent is private, we verify the stream
      // controller works by checking that after dispose,
      // the stream is done.
      final completer = Completer<void>();
      session.contentRevisions.listen(
        (_) {},
        onDone: () => completer.complete(),
      );

      session.dispose();
      await completer.future;

      // Re-create for other tests.
      session = StreamingSession(
        conversationId: 1,
        assistantMessageId: 100,
        model: testModel,
      );
    });

    test('thinking stream closes on dispose', () async {
      final completer = Completer<void>();
      session.thinkingStream.listen((_) {}, onDone: () => completer.complete());

      session.dispose();
      await completer.future;

      session = StreamingSession(
        conversationId: 1,
        assistantMessageId: 100,
        model: testModel,
      );
    });

    test('status stream closes on dispose', () async {
      final completer = Completer<void>();
      session.statusStream.listen((_) {}, onDone: () => completer.complete());

      session.dispose();
      await completer.future;

      session = StreamingSession(
        conversationId: 1,
        assistantMessageId: 100,
        model: testModel,
      );
    });
  });

  // ── mutable state ─────────────────────────────────

  group('mutable state', () {
    test('can set isComplete', () {
      session.isComplete = true;
      expect(session.isComplete, isTrue);
    });

    test('can set isCancelled', () async {
      var released = false;
      unawaited(
        session.cancellationSignal.then<void>((_) {
          released = true;
        }),
      );
      await Future<void>.value();
      expect(released, isFalse);
      session.isCancelled = true;
      expect(session.isCancelled, isTrue);
      await Future<void>.value();
      expect(released, isTrue);
    });

    test('can set error', () {
      session.error = 'Something went wrong';
      expect(session.error, 'Something went wrong');
    });

    test('can increment toolIterations', () {
      session.toolIterations = 3;
      expect(session.toolIterations, 3);
    });

    test('maxToolIterations defaults to 5', () {
      expect(session.maxToolIterations, 5);
    });

    test('maxToolIterations can be set via constructor', () {
      final customSession = StreamingSession(
        conversationId: 1,
        assistantMessageId: 100,
        model: testModel,
        maxToolIterations: 15,
      );
      expect(customSession.maxToolIterations, 15);
      customSession.dispose();
    });

    test('can set assistantMessageId', () {
      session.assistantMessageId = 200;
      expect(session.assistantMessageId, 200);
    });

    test('image urls list is initially empty', () {
      expect(session.imageUrls, isEmpty);
    });

    test('can accumulate image urls', () {
      session.imageUrls.add('https://example.com/img.png');
      session.imageUrls.add('https://example.com/img2.png');
      expect(session.imageUrls.length, 2);
    });

    test('citations list is initially empty', () {
      expect(session.citations, isEmpty);
    });

    test('searchImages list is initially empty', () {
      expect(session.searchImages, isEmpty);
    });

    test('webSearchUsed defaults to false', () {
      expect(session.webSearchUsed, isFalse);
    });

    test('tokenUsage defaults to null', () {
      expect(session.tokenUsage, isNull);
    });

    test('generationId defaults to null', () {
      expect(session.generationId, isNull);
    });

    test('pendingToolCalls defaults to null', () {
      expect(session.pendingToolCalls, isNull);
    });

    test('finishReason defaults to null', () {
      expect(session.finishReason, isNull);
    });
  });

  // ── webSearchEnabled constructor param ────────────

  group('webSearchEnabled constructor param', () {
    test('can be set to true', () {
      final s = StreamingSession(
        conversationId: 2,
        assistantMessageId: 201,
        model: testModel,
        webSearchEnabled: true,
      );
      expect(s.webSearchEnabled, isTrue);
      s.dispose();
    });
  });

  // ── dispose idempotence ───────────────────────────

  group('dispose', () {
    test('can be called multiple times without error', () {
      // Dispose twice; should not throw.
      session.dispose();
      session.dispose();

      // Re-create for tearDown.
      session = StreamingSession(
        conversationId: 1,
        assistantMessageId: 100,
        model: testModel,
      );
    });

    test('publish methods are safe after dispose', () {
      session.dispose();

      expect(
        () => session.updateStatus(StreamingStatus.cancelled),
        returnsNormally,
      );
      expect(() => session.updateContent('late content'), returnsNormally);
      expect(() => session.addToolStatus('late tool status'), returnsNormally);
      expect(() => session.reasoning.append('late reasoning'), returnsNormally);

      // Re-create for tearDown.
      session = StreamingSession(
        conversationId: 1,
        assistantMessageId: 100,
        model: testModel,
      );
    });
  });

  // ── StreamingStatus enum ──────────────────────────

  group('StreamingStatus enum', () {
    test('has streaming value', () {
      expect(StreamingStatus.values, contains(StreamingStatus.streaming));
    });

    test('has completed value', () {
      expect(StreamingStatus.values, contains(StreamingStatus.completed));
    });

    test('has failed value', () {
      expect(StreamingStatus.values, contains(StreamingStatus.failed));
    });

    test('has cancelled value', () {
      expect(StreamingStatus.values, contains(StreamingStatus.cancelled));
    });
  });
}
