// SPDX-License-Identifier: MIT
part of 'turn_loop_test.dart';

const _researchCitation = WebSearchCitation(
  url: 'https://example.org/grid',
  title: 'Grid source',
  startIndex: 0,
  endIndex: 4,
);

void researchTurnTests() {
  group('research report boundary', () {
    for (final free in [true, false]) {
      test(
        'research never synthesizes after model refusal: free=$free',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final rig = _Rig([
            OpenRouterException(
              'PRIVATE_REFUSAL',
              code: free
                  ? ApiErrorCode.freeTierBadRequest
                  : ApiErrorCode.modelNotFound,
              statusCode: free ? 403 : 404,
              rejectionReason: free ? 'model_unavailable' : null,
            ),
            const StreamingChunk(content: 'Unexpected synthesis'),
          ]);
          final outcome = await _startResearch(rig).outcome;
          expect(rig.service.calls, 1);
          expect(outcome.reason, TurnStopReason.modelFailed);
          expect(outcome.errorCode, AppErrorCode.providerModelNotFound);
          expect(
            logs.join('\n'),
            contains('errorCode=provider_model_not_found'),
          );
        },
      );
    }

    for (final free in [true, false]) {
      test('research never resends a refused credential: free=$free', () async {
        final rig = _Rig([
          OpenRouterException(
            'Invalid API key',
            code: ApiErrorCode.authError,
            statusCode: 401,
            isFreeTierAuthFailure: free,
          ),
          const StreamingChunk(content: 'Unexpected synthesis'),
        ]);
        final outcome = await _startResearch(rig).outcome;
        expect(rig.service.calls, 1);
        expect(outcome.reason, TurnStopReason.modelFailed);
        expect(outcome.closingCause, 'model_unavailable');
        // A free-tier refusal keeps its own code, as the others do.
        expect(
          outcome.errorCode,
          free
              ? AppErrorCode.providerAuthenticationFailed
              : AppErrorCode.agentModelAuthFailed,
        );
        expect(outcome.freeTierAuthFailure, free);
      });
    }

    for (final free in [true, false]) {
      for (final write in ['report', 'cleanup']) {
        test(
          'a failed write after a refused credential is the stop: free=$free, write=$write',
          () async {
            final rig = _Rig([
              OpenRouterException(
                'Invalid API key',
                code: ApiErrorCode.authError,
                statusCode: 401,
                isFreeTierAuthFailure: free,
              ),
              const StreamingChunk(content: 'Unexpected synthesis'),
            ]);
            if (write == 'report') {
              rig.store.failAssistantTextAppend = true;
            } else {
              rig.store.beforeClearActive = () async =>
                  throw const SessionPersistenceException('state_patch');
            }
            final outcome = await _startResearch(rig).outcome;
            expect(rig.service.calls, 1);
            expect(outcome.reason, TurnStopReason.persistenceFailed);
            expect(outcome.errorCode, AppErrorCode.agentSessionPersistFailed);
            // The storage failure is shown, as it is for a paid key.
            expect(outcome.freeTierAuthFailure, isFalse);
          },
        );
      }
    }

    for (final network in [false, true]) {
      test(
        '${network ? 'network' : 'length'} exhaustion still runs the reserved report',
        () async {
          final rig = _Rig([
            const StreamingChunk(
              content: '{"sources":[',
              finishReason: 'length',
            ),
            network
                ? const _Partial(StreamingChunk(content: '{"sources":[]}'))
                : const StreamingChunk(
                    content: '{"sources":[]}',
                    finishReason: 'length',
                  ),
            const StreamingChunk(
              content: '{"sources":[]}',
              citations: [_researchCitation],
            ),
          ]);
          final outcome = await _startResearch(
            rig,
            policy: const TurnPolicy(
              maxIterations: 5,
              maxLengthContinuations: 1,
            ),
          ).outcome;
          _expectLocalResearchReport(rig, outcome);
          expect(rig.service.calls, 3);
          expect(
            rig.service.seen.last.last.content,
            contains('Write the final report NOW'),
          );
          expect(
            outcome.reason,
            network
                ? TurnStopReason.networkInterrupted
                : TurnStopReason.outputLimit,
          );
        },
      );
    }

    for (final fragment in [
      ('ledger prefix', '{"sources":[', '{"sources":[]}'),
      ('prose prefix', 'Earlier notes.', '{"sources":[]}'),
      ('other JSON after prose', 'Earlier notes.', '{"data":[]}'),
    ]) {
      test(
        '${fragment.$1} plus JSON ends with only the local report',
        () async {
          final rig = _Rig([
            StreamingChunk(content: fragment.$2, finishReason: 'length'),
            StreamingChunk(
              content: fragment.$3,
              citations: [_researchCitation],
            ),
          ]);
          final outcome = await _startResearch(rig).outcome;
          _expectLocalResearchReport(rig, outcome);
          expect(rig.service.calls, 2);
          expect(outcome.reason, TurnStopReason.completed);
        },
      );
    }

    for (final synthesis in [false, true]) {
      test(
        '${synthesis ? 'reserved' : 'direct'} JSON replacement clears model citations',
        () async {
          final rig = _Rig([
            const StreamingChunk(
              content: '{"sources":[]}',
              citations: [_researchCitation],
            ),
          ]);
          final outcome = await _startResearch(
            rig,
            policy: TurnPolicy(maxIterations: synthesis ? 0 : 5),
          ).outcome;
          _expectLocalResearchReport(rig, outcome);
          expect(rig.service.calls, 1);
        },
      );
    }

    for (final earlier in ['Earlier notes.', 'Grid']) {
      test('joining $earlier clears shifted citation positions', () async {
        final rig = _Rig([
          StreamingChunk(content: earlier, finishReason: 'length'),
          const StreamingChunk(content: 'Grid', citations: [_researchCitation]),
        ]);
        final outcome = await _startResearch(rig).outcome;
        expect(outcome.finalText, '$earlier\nGrid');
        expect(rig.store.rows.last.text, outcome.finalText);
        expect(outcome.citations, isEmpty);
        expect(rig.store.rows.last.display.citations, isEmpty);
      });
    }

    for (final research in [false, true]) {
      test(
        '${research ? 'research' : 'normal'} prose keeps model citations',
        () async {
          final rig = _Rig([
            const StreamingChunk(
              content: 'Grid upgrades are needed.',
              citations: [_researchCitation],
            ),
          ]);
          final outcome =
              await (research ? _startResearch(rig) : rig.start()).outcome;
          expect(outcome.reason, TurnStopReason.completed);
          expect(outcome.finalText, 'Grid upgrades are needed.');
          expect(rig.store.rows.last.text, outcome.finalText);
          _expectGridCitation(rig, outcome);
          expect(rig.service.calls, 1);
        },
      );
    }

    test(
      'reserved prose keeps fresh citations after discarded partial JSON',
      () async {
        final rig = _Rig([
          const StreamingChunk(content: '{"sources":[', finishReason: 'length'),
          const StreamingChunk(
            content: 'Grid upgrades are needed.',
            citations: [_researchCitation],
          ),
        ]);
        final outcome = await _startResearch(
          rig,
          policy: const TurnPolicy(maxIterations: 5, maxLengthContinuations: 0),
        ).outcome;
        expect(outcome.finalText, 'Grid upgrades are needed.');
        expect(rig.store.rows.last.text, outcome.finalText);
        _expectGridCitation(rig, outcome);
        expect(rig.service.calls, 2);
      },
    );

    testWidgets('research synthesis gets the reserve left inside its limit', (
      tester,
    ) async {
      final trace = _BudgetTrace();
      final synthesis = Completer<StreamingChunk>();
      final rig = _Rig(
        [_toolChunk('read_file'), synthesis.future],
        specs: [readSpec],
        now: tester.binding.clock.now,
      );
      rig.gateway.wait = Completer<void>().future;
      TurnOutcome? outcome;
      unawaited(
        _startResearch(
          rig,
          base: rig.request(trace: trace),
        ).outcome.then((value) => outcome = value),
      );
      await tester.pump();
      // Research cuts the limit to 4:00; its 60 s reserve starts at 3:00.
      await tester.pump(const Duration(minutes: 3));
      await tester.pump();
      expect(rig.service.calls, 2, reason: 'synthesis starts at 3:00');
      final closing = trace.records.where(
        (record) =>
            record.$1 == AgentTraceKind.budget &&
            record.$2['action'] == 'closing_started',
      );
      expect(closing.single.$2['activeMs'], 180000);
      expect(closing.single.$2['windowMs'], 60000);
      // The synthesis answers 50 s after it starts, past the old 45 s bound.
      await tester.pump(const Duration(seconds: 49));
      expect(outcome, isNull);
      await tester.pump(const Duration(seconds: 1));
      synthesis.complete(
        const StreamingChunk(content: 'Research report written in time.'),
      );
      await tester.pump();
      await tester.pump();
      expect(
        outcome!.finalText,
        startsWith('Research report written in time.'),
      );
      expect(rig.service.calls, 2);
    });
  });
}

TurnHandle _startResearch(
  _Rig rig, {
  TurnPolicy policy = const TurnPolicy(maxIterations: 5),
  TurnRequest? base,
}) {
  final request = base ?? rig.request(policy: policy);
  return rig.loop.start(
    TurnRequest(
      scope: request.scope,
      prompt: request.prompt,
      newInput: request.newInput,
      policy: request.policy,
      steering: request.steering,
      ephemeralPrefix: [
        SessionMessage(
          id: -1,
          sessionId: rig.store.session.id,
          seq: -1,
          role: SessionRole.user,
          kind: SessionMessageKind.normal,
          content: const [
            SessionTextPart('Use the deep-research skill for this request.'),
          ],
          active: true,
          createdAt: DateTime.utc(2026, 10, 16),
        ),
      ],
    ),
  );
}

void _expectLocalResearchReport(_Rig rig, TurnOutcome outcome) {
  expect(
    outcome.finalText,
    startsWith(researchLocalizations().agentRuntimeTurnPartiallyFailed),
  );
  expect(
    outcome.finalText,
    isNot(contains('# ${researchLocalizations().report}')),
  );
  expect(outcome.finalText, contains('No sources'));
  expect(outcome.finalText, contains('Gaps'));
  expect(outcome.finalText, isNot(contains('{')));
  expect(rig.store.rows.last.text, outcome.finalText);
  expect(rig.store.rows.last.id, outcome.finalAssistantMessageId);
  expect(outcome.citations, isEmpty);
  expect(rig.store.rows.last.display.citations, isEmpty);
}

void _expectGridCitation(_Rig rig, TurnOutcome outcome) {
  final citation = outcome.citations.single;
  expect(citation.url, _researchCitation.url);
  expect(citation.title, _researchCitation.title);
  expect(citation.startIndex, _researchCitation.startIndex);
  expect(citation.endIndex, _researchCitation.endIndex);
  final saved = rig.store.rows.last.display.citations.single;
  expect(saved.url, citation.url);
  expect(saved.title, citation.title);
  expect(saved.startIndex, citation.startIndex);
  expect(saved.endIndex, citation.endIndex);
}
