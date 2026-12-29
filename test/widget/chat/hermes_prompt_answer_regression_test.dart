// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_app.dart';

final _owner = Object();
HermesPrompt _prompt({
  String version = 'a',
  HermesPromptState state = HermesPromptState.open,
  HermesPendingPromptAnswer? pending,
}) => HermesPrompt(
  body: 'PRIVATE-PROMPT',
  promptId: 'abcdef.12345678',
  promptVersion: version * 64,
  kind: HermesPromptKind.approval,
  options: const [
    HermesPromptOption(id: 'once', label: 'Allow Once'),
    HermesPromptOption(id: 'session', label: 'Allow Session'),
    HermesPromptOption(id: 'deny', label: 'Deny'),
  ],
  state: state,
  pendingAnswer: pending,
  ownerEvidence: HermesPromptOwnerEvidence.matching,
  selectedOptionId: null,
);

Widget _app(HermesPromptAnswerCallback answer, {HermesPrompt? prompt}) =>
    createTestApp(
      overrides: const [],
      child: Scaffold(
        body: HermesPromptCard(
          promptLocalMessageId: 41,
          promptOwner: _owner,
          prompt: prompt ?? _prompt(),
          onAnswer: answer,
        ),
      ),
    );

void main() {
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  for (final option in ['once', 'session', 'deny']) {
    testWidgets('one $option tap submits; rapid double tap sends once', (
      tester,
    ) async {
      final held = Completer<HermesPromptAnswerActionResult>();
      final calls = <String>[];
      await tester.pumpWidget(
        _app((_, id) {
          calls.add(id);
          return held.future;
        }),
      );
      final button = find.byKey(ValueKey('hermes-prompt-option-$option'));
      // No pump between taps: the old enabled callback can still be installed.
      await tester.tap(button);
      await tester.tap(button);
      expect(calls, [option]);
      held.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Response submitted to relay.'), findsOneWidget);
    });
  }

  for (final encrypted in [false, true]) {
    testWidgets('queued answer sends once when ready encrypted=$encrypted', (
      tester,
    ) async {
      var ready = false;
      final handle = tester.ensureSemantics();
      final sent = <String>[];
      final acknowledgement = Completer<HermesPromptAnswerActionResult>();
      Future<HermesPromptAnswerActionResult> answer(
        int _,
        String option,
      ) async {
        if (!ready) {
          return HermesPromptAnswerActionResult(
            state: encrypted
                ? HermesPromptAnswerActionState.notAttempted
                : HermesPromptAnswerActionState.preparationNotStarted,
            reason: encrypted ? 'readiness_not_ready' : null,
          );
        }
        sent.add(option);
        return acknowledgement.future;
      }

      await tester.pumpWidget(_app(answer));
      await tester.tap(find.text('Allow Session'));
      await tester.pump();
      expect(find.text('Connecting… your answer will be sent.'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is ButtonStyleButton),
        findsNothing,
      );
      expect(find.text('Allow Session'), findsOneWidget);
      expect(find.text('Allow Once'), findsNothing);
      expect(find.text('Deny'), findsNothing);
      final semantics = tester.getSemantics(
        find.byKey(const ValueKey('hermes-prompt-sending')),
      );
      expect(semantics.label, 'Allow Session, Sending...');
      expect(
        semantics.getSemanticsData().hasAction(SemanticsAction.tap),
        isFalse,
      );
      await tester.tap(find.text('Allow Session'), warnIfMissed: false);
      ready = true;
      await tester.pump(const Duration(milliseconds: 100));
      expect(sent, ['session']);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(
        find.byWidgetPredicate((w) => w is ButtonStyleButton),
        findsNothing,
      );
      await tester.pump(const Duration(seconds: 5));
      expect(sent, ['session']);
      acknowledgement.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: 'stable-answer',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Response submitted to relay.'), findsOneWidget);
      await tester.pumpWidget(
        _app(answer, prompt: _prompt(state: HermesPromptState.acknowledged)),
      );
      await tester.pumpAndSettle();
      expect(find.text('An answer was received.'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(sent, ['session']);
      expect(logs.join(), contains('reason=queued_while_not_ready'));
      expect(logs.join(), contains('reason=auto_sent_after_ready'));
      expect(logs.join(), contains('waitMs='));
      expect(logs.join(), isNot(contains('PRIVATE-PROMPT')));
      handle.dispose();
    });
  }

  testWidgets('readiness deadline shows failure and explicit Retry', (
    tester,
  ) async {
    var ready = false;
    var sent = 0;
    await tester.pumpWidget(
      _app((_, _) async {
        if (!ready) {
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.preparationNotStarted,
          );
        }
        sent++;
        return const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        );
      }),
    );
    await tester.tap(find.text('Allow Session'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 119));
    expect(find.text('Retry'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.text('Response could not be submitted.'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(logs.join(), contains('event=chat.hermes_prompt_answer.timed_out'));
    expect(logs.join(), contains('reason=readiness_gave_up'));
    expect(logs.join(), contains('errorCode=provider_timeout'));
    ready = true;
    await tester.pump(const Duration(seconds: 1));
    expect(sent, 0);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(sent, 1);
  });

  testWidgets('expiry wins over a queued choice', (tester) async {
    var ready = false;
    var sent = 0;
    Future<HermesPromptAnswerActionResult> answer(int _, String option) async {
      if (!ready) {
        return const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.preparationNotStarted,
        );
      }
      sent++;
      return const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      );
    }

    await tester.pumpWidget(_app(answer));
    await tester.tap(find.text('Allow Session'));
    await tester.pump();
    await tester.pumpWidget(
      _app(
        answer,
        prompt: _prompt(state: HermesPromptState.responseWindowClosed),
      ),
    );
    ready = true;
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pumpAndSettle();
    expect(sent, 0);
    expect(find.text('This request is no longer available.'), findsOneWidget);
    expect(logs.join(), contains('reason=queued_prompt_unavailable'));
    await tester.pump(const Duration(seconds: 30));
    expect(sent, 0);
    expect(logs.join(), isNot(contains('reason=readiness_gave_up')));
  });

  for (final replaced in [false, true]) {
    testWidgets(
      'queued choice retires on dispose or replacement replaced=$replaced',
      (tester) async {
        var calls = 0;
        Future<HermesPromptAnswerActionResult> answer(
          int _,
          String option,
        ) async {
          calls++;
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.preparationNotStarted,
          );
        }

        await tester.pumpWidget(_app(answer));
        await tester.tap(find.text('Allow Session'));
        await tester.pump();
        await tester.pumpWidget(
          replaced
              ? _app(answer, prompt: _prompt(version: 'b'))
              : const SizedBox(),
        );
        await tester.pump();
        final before = calls;
        await tester.pump(const Duration(seconds: 30));
        expect(calls, before);
        expect(logs.join(), contains('reason=queued_prompt_unavailable'));
        expect(logs.join(), isNot(contains('reason=readiness_gave_up')));
      },
    );
  }

  testWidgets(
    'readiness deadline does not time out an already dispatched answer',
    (tester) async {
      var ready = false;
      final sent = Completer<HermesPromptAnswerActionResult>();
      await tester.pumpWidget(
        _app((_, _) {
          if (!ready) {
            return Future.value(
              const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.preparationNotStarted,
              ),
            );
          }
          return sent.future;
        }),
      );
      await tester.tap(find.text('Allow Session'));
      await tester.pump();
      ready = true;
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(seconds: 25));
      sent.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: 'stable-answer',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Response submitted to relay.'), findsOneWidget);
      expect(logs.join(), isNot(contains('reason=readiness_gave_up')));
    },
  );

  testWidgets('acknowledgement deadline Retry joins the still running send', (
    tester,
  ) async {
    final held = Completer<HermesPromptAnswerActionResult>();
    var calls = 0;
    await tester.pumpWidget(
      _app((_, _) {
        calls++;
        return held.future;
      }),
    );
    await tester.tap(find.text('Allow Session'));
    await tester.pump();
    expect(find.byWidgetPredicate((w) => w is ButtonStyleButton), findsNothing);
    await tester.pump(const Duration(seconds: 119));
    expect(find.text('Retry'), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(find.text('Response not confirmed.'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(logs.join(), contains('reason=acknowledgement_gave_up'));
    expect(logs.join(), contains('errorCode=provider_timeout'));
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(calls, 1);
    held.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Response submitted to relay.'), findsOneWidget);
    expect(calls, 1);
  });

  for (final failed in [false, true]) {
    testWidgets('late callback after acknowledgement deadline failed=$failed', (
      tester,
    ) async {
      final held = Completer<HermesPromptAnswerActionResult>();
      await tester.pumpWidget(_app((_, _) => held.future));
      await tester.tap(find.text('Allow Session'));
      await tester.pump();
      await tester.pump(const Duration(minutes: 2));
      await tester.pump();
      expect(find.text('Response not confirmed.'), findsOneWidget);
      if (failed) {
        held.completeError(StateError('PRIVATE-LATE-ERROR'));
      } else {
        held.complete(
          const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          ),
        );
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      if (failed) {
        expect(logs.join(), contains('reason=late_callback_failed'));
        expect(logs.join(), contains('errorRuntimeType=StateError'));
        expect(logs.join(), contains('errorCode=hermes_prompt_answer_failed'));
        expect(logs.join(), isNot(contains('PRIVATE-LATE-ERROR')));
      } else {
        expect(find.text('Response submitted to relay.'), findsOneWidget);
        expect(find.text('Retry'), findsNothing);
        expect(logs.join(), contains('reason=late_acknowledged'));
      }
    });
  }

  testWidgets('late acknowledged projection settles without a second tap', (
    tester,
  ) async {
    Future<HermesPromptAnswerActionResult> answer(int _, String _) async =>
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitUnknown,
          answerId: 'our-answer',
        );
    await tester.pumpWidget(_app(answer));
    await tester.tap(find.text('Allow Session'));
    await tester.pump();
    const pending = HermesPendingPromptAnswer(
      answerId: 'our-answer',
      optionId: 'session',
      deviceId: 'device',
      deviceGeneration: 'generation',
      state: HermesPromptPendingState.submitUnknown,
      attemptFence: 1,
      retryCount: 0,
      hadAmbiguousAttempt: true,
      failureReason: HermesPromptAnswerFailureReason.ambiguousTransport,
      restoreQuarantined: false,
    );
    await tester.pumpWidget(_app(answer, prompt: _prompt(pending: pending)));
    await tester.pump(const Duration(seconds: 60));
    expect(find.text('Retry'), findsNothing);
    await tester.pumpWidget(
      _app(answer, prompt: _prompt(state: HermesPromptState.acknowledged)),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Response not confirmed.'), findsNothing);
    expect(logs.join(), isNot(contains('reason=acknowledgement_gave_up')));
    expect(logs.join(), contains('event=chat.hermes_prompt_answer.ok'));
  });

  testWidgets(
    'queued answer uses the fresh route callback with the same owner',
    (tester) async {
      await tester.pumpWidget(
        _app(
          (_, _) async => const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.preparationNotStarted,
          ),
        ),
      );
      await tester.tap(find.text('Allow Session'));
      await tester.pump();
      final sent = <String>[];
      await tester.pumpWidget(
        _app((_, option) async {
          sent.add(option);
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        }),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(sent, ['session']);
    },
  );

  for (final reason in ['route_owner_changed', 'admission_refused']) {
    testWidgets('an unsent $reason follows a rebound callback', (tester) async {
      final first = Completer<HermesPromptAnswerActionResult>();
      await tester.pumpWidget(_app((_, _) => first.future));
      await tester.tap(find.text('Allow Session'));
      await tester.pump();
      final sent = <String>[];
      await tester.pumpWidget(
        _app((_, option) async {
          sent.add(option);
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        }),
      );
      first.complete(
        HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          reason: reason,
          error: StateError('PRIVATE_REBOUND_ERROR'),
        ),
      );
      await tester.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pumpAndSettle();
      expect(sent, ['session']);
      expect(logs.join(), contains('reason=callback_rebound_no_dispatch'));
      expect(logs.join(), contains('errorRuntimeType=StateError'));
      expect(logs.join(), contains('errorCode=hermes_send_refused'));
      expect(logs.join(), isNot(contains('PRIVATE_REBOUND_ERROR')));
    });
  }

  testWidgets('unexpected callback failure preserves choice for Retry', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      _app((_, _) async {
        if (++calls == 1) throw StateError('PRIVATE-EXCEPTION');
        return const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        );
      }),
    );
    await tester.tap(find.text('Allow Once'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Allow Once'), findsNothing);
    expect(find.text('Allow Session'), findsNothing);
    expect(find.text('Deny'), findsNothing);
    expect(
      logs,
      contains(
        allOf(
          contains('event=chat.hermes_prompt_answer.failed'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=hermes_prompt_answer_failed'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE-EXCEPTION')));
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(calls, 2);
  });

  for (final (code, state, label) in [
    (
      'prompt_outdated',
      HermesPromptAnswerActionState.unavailable,
      'This request is no longer available.',
    ),
    (
      'idempotency_conflict',
      HermesPromptAnswerActionState.failed,
      'Response could not be submitted.',
    ),
  ]) {
    testWidgets(
      'connector refusal $code logs degraded and shows exact result',
      (tester) async {
        await tester.pumpWidget(
          _app(
            (_, _) async => HermesPromptAnswerActionResult(
              state: state,
              answerId: '22222222-2222-4222-8222-222222222222',
              reason: code,
              connectorCode: code,
              error: StateError('PRIVATE-REFUSAL'),
            ),
          ),
        );
        await tester.tap(find.text('Allow Once'));
        await tester.pumpAndSettle();
        expect(find.text(label), findsOneWidget);
        expect(find.text('Response not confirmed.'), findsNothing);
        expect(
          find.text('Retry'),
          state == HermesPromptAnswerActionState.failed
              ? findsOneWidget
              : findsNothing,
        );
        expect(
          logs.where(
            (l) => l.contains('event=chat.hermes_prompt_answer.degraded'),
          ),
          hasLength(1),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('connectorCode=$code'),
              contains('errorCode=hermes_connector_refused'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE-REFUSAL')));
      },
    );
  }

  for (final ours in [false, true]) {
    testWidgets(
      'settlement before callback returns keeps exact answer identity ours=$ours',
      (tester) async {
        final held = Completer<HermesPromptAnswerActionResult>();
        Future<HermesPromptAnswerActionResult> answer(int id, String option) =>
            held.future;
        await tester.pumpWidget(_app(answer));
        await tester.tap(find.text('Allow Once'));
        await tester.pump();
        final pending = HermesPendingPromptAnswer(
          answerId: ours ? 'our-answer' : 'different-answer',
          optionId: 'once',
          deviceId: 'device',
          deviceGeneration: 'generation',
          state: HermesPromptPendingState.submitUnknown,
          attemptFence: 1,
          retryCount: 0,
          hadAmbiguousAttempt: true,
          failureReason: HermesPromptAnswerFailureReason.ambiguousTransport,
          restoreQuarantined: false,
        );
        await tester.pumpWidget(
          _app(answer, prompt: _prompt(pending: pending)),
        );
        await tester.pump();
        await tester.pumpWidget(
          _app(answer, prompt: _prompt(state: HermesPromptState.submitted)),
        );
        await tester.pump();
        held.complete(
          const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitUnknown,
            answerId: 'our-answer',
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('Response not confirmed.'),
          ours ? findsNothing : findsOneWidget,
        );
      },
    );
  }

  testWidgets('late accepted projection removes the local unknown label', (
    tester,
  ) async {
    Future<HermesPromptAnswerActionResult> answer(
      int id,
      String option,
    ) async => const HermesPromptAnswerActionResult(
      state: HermesPromptAnswerActionState.submitUnknown,
      answerId: 'our-answer',
    );
    await tester.pumpWidget(_app(answer));
    await tester.tap(find.text('Allow Once'));
    await tester.pump();
    expect(find.byKey(const ValueKey('hermes-prompt-sending')), findsOneWidget);
    await tester.pump(const Duration(minutes: 2));
    await tester.pumpAndSettle();
    expect(find.text('Response not confirmed.'), findsOneWidget);
    const pending = HermesPendingPromptAnswer(
      answerId: 'our-answer',
      optionId: 'once',
      deviceId: 'device',
      deviceGeneration: 'generation',
      state: HermesPromptPendingState.submitUnknown,
      attemptFence: 1,
      retryCount: 0,
      hadAmbiguousAttempt: true,
      failureReason: HermesPromptAnswerFailureReason.ambiguousTransport,
      restoreQuarantined: false,
    );
    await tester.pumpWidget(_app(answer, prompt: _prompt(pending: pending)));
    await tester.pumpAndSettle();
    await tester.pumpWidget(
      _app(answer, prompt: _prompt(state: HermesPromptState.submitted)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Response not confirmed.'), findsNothing);
  });

  testWidgets(
    'outdated refusal allows only a new version and explicit new tap',
    (tester) async {
      var calls = 0;
      Future<HermesPromptAnswerActionResult> answer(
        int id,
        String option,
      ) async {
        calls++;
        return const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.unavailable,
          answerId: 'old-answer',
        );
      }

      await tester.pumpWidget(_app(answer));
      await tester.tap(find.text('Allow Once'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-prompt-option-once')),
            )
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(_app(answer, prompt: _prompt(version: 'b')));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-prompt-option-once')),
            )
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.text('Allow Once'));
      await tester.pumpAndSettle();
      expect(calls, 2);
    },
  );

  testWidgets('held answer ignores second tap and logs one operation', (
    tester,
  ) async {
    final held = Completer<HermesPromptAnswerActionResult>();
    var calls = 0;
    await tester.pumpWidget(
      _app((_, _) {
        calls++;
        return held.future;
      }),
    );
    await tester.tap(find.text('Allow Once'));
    await tester.pump();
    await tester.tap(find.text('Allow Once'));
    await tester.pump();
    expect(calls, 1);
    held.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      logs.where((l) => l.contains('event=chat.hermes_prompt_answer.started')),
      hasLength(1),
    );
    expect(
      logs.where((l) => l.contains('event=chat.hermes_prompt_answer.ok')),
      hasLength(1),
    );
  });
}
