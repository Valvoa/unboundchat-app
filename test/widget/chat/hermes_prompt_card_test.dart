// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_send_provider.dart';
import '../../helpers/test_database.dart';
import '../../helpers/hermes_send_fixture.dart';

import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/workbench_surface.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

final _promptOwner = Object();

HermesPrompt _prompt({
  HermesPromptState state = HermesPromptState.open,
  HermesPromptOwnerEvidence owner = HermesPromptOwnerEvidence.matching,
  HermesPendingPromptAnswer? pending,
  HermesPromptKind kind = HermesPromptKind.approval,
  List<HermesPromptOption>? options,
  String? selectedOptionId,
  bool? multiSelect,
  String body = 'Allow the exact authenticated operation?',
  String promptId = 'abcdef.12345678',
  String? promptVersion,
}) => HermesPrompt(
  body: body,
  multiSelect: multiSelect,
  promptId: promptId,
  promptVersion: promptVersion,
  kind: kind,
  options:
      options ??
      const [
        HermesPromptOption(
          id: 'once',
          label: 'Allow Once',
          style: HermesPromptOptionStyle.primary,
        ),
        HermesPromptOption(
          id: 'deny',
          label: 'Deny',
          style: HermesPromptOptionStyle.danger,
        ),
      ],
  state: state,
  ownerEvidence: owner,
  selectedOptionId: selectedOptionId,
  pendingAnswer: pending,
);

HermesPendingPromptAnswer _pending(
  HermesPromptPendingState state, {
  bool restored = false,
  String optionId = 'once',
  String answerId = 'answer',
}) => HermesPendingPromptAnswer(
  answerId: answerId,
  optionId: optionId,
  deviceId: 'device',
  deviceGeneration: 'generation',
  state: state,
  attemptFence: 1,
  retryCount: 0,
  hadAmbiguousAttempt: false,
  failureReason: state == HermesPromptPendingState.failed
      ? HermesPromptAnswerFailureReason.knownRejection
      : null,
  restoreQuarantined: restored,
);

Widget _app(
  HermesPrompt prompt, {
  HermesPromptAnswerCallback? onAnswer,
  HermesPromptOtherCallback? onOther,
  HermesPromptSendTextCallback? onSendSelectionText,
  Object? promptOwner,
  HermesConversationAddress? conversationAddress,
  int promptLocalMessageId = 41,
  double textScale = 1.0,
  ThemeData? theme,
}) => createTestApp(
  overrides: const [],
  theme: theme,
  child: Scaffold(
    body: Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: SelectionArea(
          child: HermesPromptCard(
            key: const ValueKey('prompt'),
            promptLocalMessageId: promptLocalMessageId,
            conversationAddress: conversationAddress,
            prompt: prompt,
            promptOwner: promptOwner ?? _promptOwner,
            onAnswer: onAnswer,
            onOtherSubmitted: onOther,
            onSendSelectionText: onSendSelectionText,
          ),
        ),
      ),
    ),
  ),
);

HermesPrompt _clarify(
  List<String> labels, {
  HermesPromptState state = HermesPromptState.open,
}) => _prompt(
  state: state,
  multiSelect: true,
  kind: HermesPromptKind.clarify,
  options: [
    for (var index = 0; index < labels.length; index++)
      HermesPromptOption(id: 'c$index', label: labels[index]),
    const HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
  ],
);

Finder _multiSend() => find.byKey(const ValueKey('hermes-prompt-multi-send'));

Finder _ownAnswer() => find.byKey(const ValueKey('hermes-prompt-own-answer'));

Finder _checkRow(String optionId) =>
    find.byKey(ValueKey('hermes-prompt-check-$optionId'));

Future<void> _check(WidgetTester tester, String optionId) async {
  await tester.tap(_checkRow(optionId));
  await tester.pump();
}

Future<void> _type(WidgetTester tester, String text) async {
  await tester.enterText(_ownAnswer(), text);
  await tester.pump();
}

Checkbox _box(WidgetTester tester, String optionId) => tester.widget<Checkbox>(
  find.descendant(of: _checkRow(optionId), matching: find.byType(Checkbox)),
);

List<HermesPromptOption> _options(List<String> labels) => [
  for (var index = 0; index < labels.length; index++)
    HermesPromptOption(id: 'c$index', label: labels[index]),
];

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  testWidgets('terminal prompt event retains local refusal enum', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await tester.pumpWidget(
      _app(
        _prompt(options: _options(['A', 'B'])),
        onAnswer: (_, _) async => throw const HermesMessengerException(
          HermesMessengerFailure.promptUnavailable,
        ),
      ),
    );
    await tester.tap(find.text('A'));
    await tester.pumpAndSettle();
    final terminal = logs
        .where(
          (line) => line.contains('event=chat.hermes_prompt_answer.blocked'),
        )
        .single;
    expect(terminal, contains('reason=prompt_unavailable'));
    expect(terminal, contains('errorCode=hermes_send_refused'));
  });

  testWidgets('known denial wins over a late local submitted result', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final answer = Completer<HermesPromptAnswerActionResult>();
    Future<HermesPromptAnswerActionResult> onAnswer(
      int localId,
      String optionId,
    ) => answer.future;
    await tester.pumpWidget(_app(_prompt(), onAnswer: onAnswer));
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-option-deny')));
    await tester.pump();
    await tester.pumpWidget(
      _app(
        _prompt(
          state: HermesPromptState.acknowledged,
          selectedOptionId: 'deny',
        ),
        onAnswer: onAnswer,
      ),
    );
    answer.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
        answerId: 'answer',
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Permission denied'), findsOneWidget);
    expect(logs.join(), contains('reason=denied'));
    expect(find.text('Response submitted to relay.'), findsNothing);
  });

  testWidgets(
    'prompt dispatch pre-check failure shows error and only allows Retry',
    (tester) async {
      final db = createTestDatabase();
      addTearDown(db.close);
      // This dispatch fixture has no icon owner. Keep binding's unrelated
      // classifier work out of the widget's fake-clock lifetime.
      final repository = DriftHermesMessengerRepository(
        db,
        iconOwnerIsCurrent: () => false,
      );
      final fixture = HermesSendFixture();
      addTearDown(fixture.dispose);
      final container = ProviderContainer(
        overrides: [
          ...fixture.overrides,
          databaseProvider.overrideWithValue(db),
          hermesMessengerRepositoryProvider.overrideWithValue(repository),
          hermesRecoveryRepositoryProvider.overrideWithValue(repository),
        ],
      );
      addTearDown(container.dispose);
      var current = true;
      final owner = await tester.runAsync(() async {
        final chat = await repository.bindChannel(
          gatewayId: 'gateway',
          localDeviceId: hermesSendDeviceId,
          channelId: 'channel',
          displayName: 'Stock',
        );
        await adoptHermesRecipient(repository, 'gateway');
        return prepareHermesSend(
          container,
          chat.conversationId,
          callerIsCurrent: () => current,
        );
      });
      var sends = 0;
      await tester.pumpWidget(
        _app(
          _prompt(),
          onAnswer: (_, option) {
            current = false;
            return owner!.dispatch(() async {
              sends++;
              return const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.submitted,
              );
            });
          },
        ),
      );
      await tester.tap(find.text('Allow Once'));
      await settleHermesSend(tester);
      expect(tester.takeException(), isNull);
      expect(sends, 0);
      expect(find.text('Submitting'), findsNothing);
      expect(
        find.text('Hermes could not complete this action right now.'),
        findsOneWidget,
      );
      expect(find.text('Allow Once'), findsNothing);
      expect(find.text('Deny'), findsNothing);
      final button = tester.widget<ButtonStyleButton>(
        find.ancestor(
          of: find.text('Retry'),
          matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
        ),
      );
      expect(button.onPressed, isNotNull);
      await tester.runAsync(repository.settleIconAssignments);
    },
  );

  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final state in [
        'open',
        'local_submitted',
        if (brightness == Brightness.dark && !formFactor.isDesktop) 'answered',
        if (!formFactor.isDesktop) 'sending',
      ]) {
        final submitted = state == 'local_submitted';
        final answered = state == 'answered';
        final sending = state == 'sending';
        testWidgets('approval $state ${brightness.name} ${formFactor.name} golden', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            // Let the button color and border animations settle after the tap.
            tickerModeEnabled: submitted,
            home: Scaffold(
              body: SingleChildScrollView(
                child: RepaintBoundary(
                  key: const ValueKey('approval-golden'),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: HermesPromptCard(
                      promptLocalMessageId: 41,
                      promptOwner: _promptOwner,
                      prompt: _prompt(
                        body:
                            'Run this command:\nflutter test --no-pub test/widget/chat/',
                        state: answered
                            ? HermesPromptState.acknowledged
                            : HermesPromptState.open,
                        selectedOptionId: answered ? 'once' : null,
                        pending: sending
                            ? _pending(
                                HermesPromptPendingState.sending,
                                optionId: 'session',
                              )
                            : null,
                        options: const [
                          HermesPromptOption(
                            id: 'once',
                            label: 'Approve once',
                            style: HermesPromptOptionStyle.primary,
                          ),
                          HermesPromptOption(
                            id: 'session',
                            label: 'Approve for session',
                          ),
                          HermesPromptOption(
                            id: 'always',
                            label: 'Always approve',
                          ),
                          HermesPromptOption(
                            id: 'deny',
                            label: 'Deny',
                            style: HermesPromptOptionStyle.danger,
                          ),
                        ],
                      ),
                      onAnswer: (_, _) async =>
                          const HermesPromptAnswerActionResult(
                            state: HermesPromptAnswerActionState.submitted,
                          ),
                    ),
                  ),
                ),
              ),
            ),
          );
          if (submitted) {
            await tester.tap(
              find.byKey(const ValueKey('hermes-prompt-option-once')),
            );
            await tester.pumpAndSettle();
            expect(find.text('Response submitted to relay.'), findsOneWidget);
          }
          expect(tester.takeException(), isNull);
          for (final id in ['once', 'session', 'always', 'deny']) {
            final button = find.byKey(ValueKey('hermes-prompt-option-$id'));
            if (sending) {
              expect(button, findsNothing);
            } else {
              expect(
                tester.widget<ButtonStyleButton>(button).onPressed,
                answered || submitted ? isNull : isNotNull,
              );
            }
          }
          if (sending) {
            expect(find.text('Approve for session'), findsOneWidget);
            expect(find.byType(CircularProgressIndicator), findsOneWidget);
            expect(
              find.byKey(const ValueKey('hermes-prompt-state')),
              findsNothing,
            );
          }
          await expectLater(
            find.byKey(const ValueKey('approval-golden')),
            matchesGoldenFile(
              'goldens/hermes_approval_${state}_${brightness.name}_${formFactor.name}.png',
            ),
          );
        });
      }
    }
  }

  testWidgets('clarify uses a neutral question shell without approval copy', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_clarify(const ['A', 'B'])));
    expect(find.byIcon(AppIcons.helpOutline), findsOneWidget);
    expect(find.text('Hermes needs your approval'), findsNothing);
    expect(find.text('Waiting for your confirmation'), findsNothing);
    expect(
      find.text('Allow the exact authenticated operation?'),
      findsOneWidget,
    );
    expect(
      tester
          .widget<AgentWorkbenchSurface>(find.byType(AgentWorkbenchSurface))
          .tone,
      AgentWorkbenchTone.neutral,
    );
  });

  testWidgets('approval uses shared heading, icons and action styles', (
    tester,
  ) async {
    final answered = <String>[];
    await tester.pumpWidget(
      _app(
        _prompt(
          options: const [
            HermesPromptOption(
              id: 'once',
              label: 'Allow Once',
              style: HermesPromptOptionStyle.primary,
            ),
            HermesPromptOption(
              id: 'deny',
              label: 'Deny',
              style: HermesPromptOptionStyle.danger,
            ),
            HermesPromptOption(id: 'later', label: 'Later'),
          ],
        ),
        onAnswer: (id, option) async {
          expect(id, 41);
          answered.add(option);
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        },
      ),
    );
    expect(find.text('Waiting for your confirmation'), findsOneWidget);
    expect(find.text('Hermes needs your approval'), findsOneWidget);
    expect(
      find.text('Allow the exact authenticated operation?'),
      findsOneWidget,
    );
    expect(find.byIcon(AppIcons.lock), findsOneWidget);
    final primary = find.byKey(const ValueKey('hermes-prompt-option-once'));
    final danger = find.byKey(const ValueKey('hermes-prompt-option-deny'));
    final neutral = find.byKey(const ValueKey('hermes-prompt-option-later'));
    expect(
      find.descendant(of: primary, matching: find.byIcon(AppIcons.check)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: danger, matching: find.byIcon(AppIcons.close)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: neutral, matching: find.byType(Icon)),
      findsNothing,
    );
    final chroma = tester.element(primary).chroma;
    expect(
      tester.widget<FilledButton>(primary).style!.backgroundColor!.resolve({}),
      chroma.accent,
    );
    final dangerStyle = tester.widget<OutlinedButton>(danger).style!;
    expect(dangerStyle.foregroundColor!.resolve({}), chroma.danger);
    expect(
      dangerStyle.side!.resolve({})!.color,
      chroma.danger.withValues(alpha: 0.45),
    );
    expect(
      tester
          .widget<AgentWorkbenchSurface>(find.byType(AgentWorkbenchSurface))
          .tone,
      AgentWorkbenchTone.attention,
    );
    await tester.tap(primary);
    await tester.pump();
    expect(answered, ['once']);
    expect(
      tester
          .widget<AgentWorkbenchSurface>(find.byType(AgentWorkbenchSurface))
          .tone,
      AgentWorkbenchTone.neutral,
    );
    for (final button in [primary, danger, neutral]) {
      expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
    }
    expect(find.byKey(const ValueKey('hermes-prompt-state')), findsOneWidget);
  });

  testWidgets(
    'closed approval is neutral; in-flight approval stays attention',
    (tester) async {
      final pending = Completer<HermesPromptAnswerActionResult>();
      await tester.pumpWidget(
        _app(_prompt(), onAnswer: (_, _) => pending.future),
      );
      await tester.tap(find.byKey(const ValueKey('hermes-prompt-option-once')));
      await tester.pump();
      expect(
        tester
            .widget<AgentWorkbenchSurface>(find.byType(AgentWorkbenchSurface))
            .tone,
        AgentWorkbenchTone.attention,
      );
      pending.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _app(_prompt(state: HermesPromptState.responseWindowClosed)),
      );
      expect(
        tester
            .widget<AgentWorkbenchSurface>(find.byType(AgentWorkbenchSurface))
            .tone,
        AgentWorkbenchTone.neutral,
      );
      expect(
        tester
            .widget<ButtonStyleButton>(
              find.byKey(const ValueKey('hermes-prompt-option-once')),
            )
            .onPressed,
        isNull,
      );
    },
  );

  group('hermesPromptComposedAnswer', () {
    final abc = _options(const ['A', 'B', 'C']);

    test('one tick and no text answers with that option alone', () {
      expect(
        hermesPromptComposedAnswer(abc, {'c1'}, ''),
        const HermesPromptComposedAnswer(optionId: 'c1'),
      );
    });

    test('several ticks and no text keep the stock selection text', () {
      expect(
        hermesPromptComposedAnswer(abc, {'c0', 'c2'}, ''),
        const HermesPromptComposedAnswer(optionId: 'other', text: 'A, C'),
      );
    });

    test('text alone answers other and sends the text verbatim', () {
      expect(
        hermesPromptComposedAnswer(abc, <String>{}, '  use staging  '),
        const HermesPromptComposedAnswer(
          optionId: 'other',
          text: 'use staging',
        ),
      );
    });

    test('ticks plus text send the own answer as one more list item', () {
      expect(
        hermesPromptComposedAnswer(abc, {'c0', 'c2'}, 'my idea'),
        const HermesPromptComposedAnswer(
          optionId: 'other',
          text: 'A, C, my idea',
        ),
      );
    });

    test(
      'a comma inside a label never becomes a position in a mixed answer',
      () {
        final labels = _options(const ['Yes, please', 'No']);
        expect(
          hermesPromptComposedAnswer(labels, {'c0', 'c1'}, 'my idea'),
          const HermesPromptComposedAnswer(
            optionId: 'other',
            text: 'Yes, please, No, my idea',
          ),
        );
        // Without text the same selection is still a machine-parsed selection,
        // so it must keep falling back to stock positions.
        expect(
          hermesPromptComposedAnswer(labels, {'c0', 'c1'}, ''),
          const HermesPromptComposedAnswer(optionId: 'other', text: '1, 2'),
        );
      },
    );

    test('an all-digit label stays a label in a mixed answer', () {
      final labels = _options(const ['3', 'Short']);
      expect(
        hermesPromptComposedAnswer(labels, {'c0', 'c1'}, 'my idea'),
        const HermesPromptComposedAnswer(
          optionId: 'other',
          text: '3, Short, my idea',
        ),
      );
      expect(
        hermesPromptComposedAnswer(labels, {'c0', 'c1'}, ''),
        const HermesPromptComposedAnswer(optionId: 'other', text: '1, 2'),
      );
    });

    test('a recommended label loses its decoration in a mixed answer', () {
      final labels = _options(const [
        'Rebase onto main (Recommended)',
        'Merge',
      ]);
      expect(
        hermesPromptComposedAnswer(labels, {'c0'}, 'but squash first'),
        const HermesPromptComposedAnswer(
          optionId: 'other',
          text: 'Rebase onto main, but squash first',
        ),
      );
    });

    test('an own answer stock would parse as a selection is glued on', () {
      // "2" alone would be coerced into option 2; an exact label likewise.
      expect(
        hermesPromptComposedAnswer(abc, {'c0'}, '2'),
        const HermesPromptComposedAnswer(optionId: 'other', text: 'A — 2'),
      );
      expect(
        hermesPromptComposedAnswer(abc, {'c0'}, 'b, 3'),
        const HermesPromptComposedAnswer(optionId: 'other', text: 'A — b, 3'),
      );
      expect(
        hermesPromptComposedAnswer(abc, {'c0'}, '2 servers'),
        const HermesPromptComposedAnswer(
          optionId: 'other',
          text: 'A, 2 servers',
        ),
      );
    });

    test('own text naming one option with no tick answers that option', () {
      expect(
        hermesPromptComposedAnswer(abc, <String>{}, '2'),
        const HermesPromptComposedAnswer(optionId: 'c1'),
      );
      expect(
        hermesPromptComposedAnswer(abc, <String>{}, ' b '),
        const HermesPromptComposedAnswer(optionId: 'c1'),
      );
      expect(
        hermesPromptComposedAnswer(
          _options(const ['Merge', 'Rebase (Recommended)']),
          <String>{},
          'rebase',
        ),
        const HermesPromptComposedAnswer(optionId: 'c1'),
      );
    });

    test('own text that names no single option stays the own text', () {
      for (final text in const ['7', '0', '1, 3', '2 servers']) {
        expect(
          hermesPromptComposedAnswer(abc, <String>{}, text),
          HermesPromptComposedAnswer(optionId: 'other', text: text),
        );
      }
    });

    test('whitespace-only text counts as no text at all', () {
      expect(
        hermesPromptComposedAnswer(abc, {'c1'}, '   \n  '),
        const HermesPromptComposedAnswer(optionId: 'c1'),
      );
      expect(hermesPromptComposedAnswer(abc, <String>{}, '  '), isNull);
      expect(hermesPromptComposedAnswer(abc, <String>{}, ''), isNull);
    });
  });

  group('hermesPromptLabelWithoutRecommended', () {
    test('strips only a trailing suffix, case-insensitively, trimmed', () {
      expect(
        hermesPromptLabelWithoutRecommended('Rebase onto main (Recommended)'),
        'Rebase onto main',
      );
      expect(
        hermesPromptLabelWithoutRecommended('Rebase  (recommended)  '),
        'Rebase',
      );
      expect(
        hermesPromptLabelWithoutRecommended('(Recommended) first'),
        '(Recommended) first',
      );
      expect(hermesPromptLabelWithoutRecommended('Plain'), 'Plain');
      expect(hermesPromptLabelIsRecommended('Plain'), isFalse);
      expect(
        hermesPromptLabelIsRecommended('Rebase onto main (RECOMMENDED)'),
        isTrue,
      );
    });
  });

  testWidgets('same card retains the first answer until readiness recovers', (
    tester,
  ) async {
    var ready = false;
    var calls = 0;
    Future<HermesPromptAnswerActionResult> answer(int _, String _) async {
      calls++;
      return HermesPromptAnswerActionResult(
        state: ready
            ? HermesPromptAnswerActionState.submitted
            : HermesPromptAnswerActionState.preparationNotStarted,
      );
    }

    await tester.pumpWidget(_app(_prompt(), onAnswer: answer));
    final state = tester.state(find.byType(HermesPromptCard));
    final button = find.byKey(const ValueKey('hermes-prompt-option-once'));
    await tester.tap(button);
    await tester.pump();
    expect(calls, 1);
    expect(find.text('Connecting… your answer will be sent.'), findsNothing);
    expect(find.byKey(const ValueKey('hermes-prompt-sending')), findsOneWidget);
    expect(button, findsNothing);
    ready = true;
    await tester.pumpWidget(_app(_prompt(), onAnswer: answer));
    expect(
      identical(tester.state(find.byType(HermesPromptCard)), state),
      isTrue,
    );
    expect(calls, 1);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(calls, 2);
    expect(find.text('Response submitted to relay.'), findsOneWidget);
    expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
  });

  testWidgets(
    'known local acceptance freezes every option and remains visible',
    (tester) async {
      final result = Completer<HermesPromptAnswerActionResult>();
      Future<HermesPromptAnswerActionResult> answer(int _, String _) =>
          result.future;
      await tester.pumpWidget(_app(_prompt(), onAnswer: answer));

      await tester.tap(find.byKey(const ValueKey('hermes-prompt-option-once')));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('hermes-prompt-option-deny')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('hermes-prompt-sending')),
        findsOneWidget,
      );
      result.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: 'answer',
        ),
      );
      await tester.pump();
      expect(find.text('Response submitted to relay.'), findsOneWidget);

      await tester.pumpWidget(_app(_prompt()));
      await tester.pump();
      expect(find.text('Response submitted to relay.'), findsOneWidget);
    },
  );

  testWidgets(
    'pending failure and restored quarantine never expose a new choice',
    (tester) async {
      var calls = 0;
      await tester.pumpWidget(
        _app(
          _prompt(pending: _pending(HermesPromptPendingState.failed)),
          onAnswer: (_, _) async {
            calls++;
            return const HermesPromptAnswerActionResult(
              state: HermesPromptAnswerActionState.submitted,
            );
          },
        ),
      );
      expect(find.text('Response could not be submitted.'), findsOneWidget);
      await tester.tap(find.text('Allow Once'));
      expect(calls, 0);

      await tester.pumpWidget(
        _app(
          _prompt(
            pending: _pending(
              HermesPromptPendingState.submitUnknown,
              restored: true,
            ),
          ),
          onAnswer: (_, _) async => throw StateError('must not run'),
        ),
      );
      await tester.pump();
      expect(
        find.text('This older response will not be sent automatically.'),
        findsOneWidget,
      );
    },
  );

  testWidgets('remote selected state remains generic and frozen', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      _app(
        _prompt(selectedOptionId: 'once'),
        onAnswer: (_, _) async {
          calls++;
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        },
      ),
    );
    expect(find.text('An answer was received.'), findsOneWidget);
    expect(find.textContaining('submitted to relay'), findsNothing);
    await tester.tap(find.text('Allow Once'));
    expect(calls, 0);

    await tester.pumpWidget(_app(_prompt()));
    await tester.pump();
    expect(find.text('This request is no longer available.'), findsOneWidget);
  });

  testWidgets('accepted structured other only focuses ordinary composer', (
    tester,
  ) async {
    var focusRequests = 0;
    await tester.pumpWidget(
      _app(
        _prompt(
          kind: HermesPromptKind.clarify,
          options: const [
            HermesPromptOption(id: 'c0', label: 'A'),
            HermesPromptOption(
              id: 'other',
              label: '✏️ Other (type your answer)',
            ),
          ],
        ),
        onAnswer: (_, option) async {
          expect(option, 'other');
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        },
        onOther: (prefill) {
          expect(prefill, 'Own answer');
          focusRequests++;
        },
      ),
    );

    await _type(tester, 'Own answer');
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
    await tester.pump();
    expect(focusRequests, 1);
  });

  for (final sendText in [true, false]) {
    testWidgets('delayed stock acceptance continues own text once ($sendText)', (
      tester,
    ) async {
      final sent = <String>[];
      final prefilled = <String?>[];
      final sending = Completer<bool>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      HermesPrompt prompt({
        HermesPromptState state = HermesPromptState.open,
        HermesPendingPromptAnswer? pending,
        String? selected,
      }) => _prompt(
        kind: HermesPromptKind.clarify,
        options: const [
          HermesPromptOption(id: 'c0', label: 'A'),
          HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
        ],
        state: state,
        pending: pending,
        selectedOptionId: selected,
      );
      Widget app(HermesPrompt value) => _app(
        value,
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitUnknown,
          answerId: 'answer',
        ),
        onSendSelectionText: (text) {
          sent.add(text);
          return sending.future;
        },
        onOther: prefilled.add,
      );
      await tester.pumpWidget(app(prompt()));
      await _type(tester, 'Private own answer');
      await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
      await tester.pump();
      await tester.pumpWidget(
        app(
          prompt(
            pending: _pending(
              HermesPromptPendingState.submitUnknown,
              optionId: 'other',
            ),
          ),
        ),
      );
      expect(sent, isEmpty);
      expect(prefilled, isEmpty);
      final accepted = prompt(
        state: HermesPromptState.submitted,
        selected: 'other',
      );
      await tester.pumpWidget(app(accepted));
      await tester.pump();
      expect(sent, ['Private own answer']);
      // Rebuilds and later settlement must not duplicate an in-flight follow-up.
      await tester.pumpWidget(app(accepted));
      await tester.pumpWidget(
        app(prompt(state: HermesPromptState.acknowledged, selected: 'other')),
      );
      sending.complete(sendText);
      await tester.pump();
      expect(sent, ['Private own answer']);
      expect(prefilled, sendText ? isEmpty : ['Private own answer']);
      expect(
        logs.join(),
        contains(
          sendText ? 'reason=follow_up_sent' : 'reason=follow_up_prefilled',
        ),
      );
      expect(logs.join(), isNot(contains('Private own answer')));
    });
  }

  testWidgets('late stock callback continues own text after card deadline', (
    tester,
  ) async {
    final result = Completer<HermesPromptAnswerActionResult>();
    final sent = <String>[];
    await tester.pumpWidget(
      _app(
        _prompt(
          kind: HermesPromptKind.clarify,
          options: const [
            HermesPromptOption(id: 'c0', label: 'A'),
            HermesPromptOption(
              id: 'other',
              label: '✏️ Other (type your answer)',
            ),
          ],
        ),
        onAnswer: (_, _) => result.future,
        onSendSelectionText: (text) async {
          sent.add(text);
          return true;
        },
      ),
    );
    await _type(tester, 'Own answer');
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
    await tester.pump();
    await tester.pump(const Duration(minutes: 2));
    await tester.pump();
    expect(sent, isEmpty);
    result.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
        answerId: 'answer',
      ),
    );
    await tester.pump();
    expect(sent, ['Own answer']);
    await tester.pump();
    expect(sent, hasLength(1));
  });

  for (final late in [false, true]) {
    testWidgets('stock receipt before callback continues once (late=$late)', (
      tester,
    ) async {
      final result = Completer<HermesPromptAnswerActionResult>();
      final sent = <String>[];
      HermesPrompt prompt({
        HermesPromptState state = HermesPromptState.open,
        HermesPendingPromptAnswer? pending,
      }) => _prompt(
        kind: HermesPromptKind.clarify,
        options: const [
          HermesPromptOption(id: 'c0', label: 'A'),
          HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
        ],
        state: state,
        pending: pending,
        selectedOptionId: state == HermesPromptState.open ? null : 'other',
      );
      Widget app(HermesPrompt value) => _app(
        value,
        onAnswer: (_, _) => result.future,
        onSendSelectionText: (text) async {
          sent.add(text);
          return true;
        },
      );
      await tester.pumpWidget(app(prompt()));
      await _type(tester, 'Own answer');
      await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
      await tester.pump();
      await tester.pumpWidget(
        app(
          prompt(
            pending: _pending(
              HermesPromptPendingState.sending,
              optionId: 'other',
            ),
          ),
        ),
      );
      if (late) {
        await tester.pump(const Duration(minutes: 2));
        await tester.pump();
      }
      await tester.pumpWidget(app(prompt(state: HermesPromptState.submitted)));
      expect(sent, isEmpty);
      result.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitUnknown,
          answerId: 'answer',
        ),
      );
      await tester.pump();
      expect(sent, ['Own answer']);
      await tester.pumpWidget(
        app(prompt(state: HermesPromptState.acknowledged)),
      );
      expect(sent, hasLength(1));
    });
  }

  for (final state in [
    HermesPromptState.outdated,
    HermesPromptState.responseWindowClosed,
    HermesPromptState.outcomeUnknown,
  ]) {
    testWidgets('late stock acceptance cannot continue a $state prompt', (
      tester,
    ) async {
      final result = Completer<HermesPromptAnswerActionResult>();
      final sent = <String>[];
      final prefilled = <String?>[];
      Widget app(HermesPromptState state) => _app(
        _prompt(
          kind: HermesPromptKind.clarify,
          state: state,
          options: const [
            HermesPromptOption(id: 'c0', label: 'A'),
            HermesPromptOption(
              id: 'other',
              label: '✏️ Other (type your answer)',
            ),
          ],
        ),
        onAnswer: (_, _) => result.future,
        onSendSelectionText: (text) async {
          sent.add(text);
          return true;
        },
        onOther: prefilled.add,
      );
      await tester.pumpWidget(app(HermesPromptState.open));
      await _type(tester, 'Own answer');
      await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
      await tester.pump();
      await tester.pump(const Duration(minutes: 2));
      await tester.pump();
      await tester.pumpWidget(app(state));
      result.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: 'answer',
        ),
      );
      await tester.pump();
      expect(sent, isEmpty);
      expect(prefilled, isEmpty);
    });
  }

  for (final boundary in [
    'prompt',
    'version',
    'route',
    'message',
    'owner',
    'unmatched_answer',
    'owner_evidence',
  ]) {
    testWidgets('delayed stock follow-up respects $boundary fence', (
      tester,
    ) async {
      final sent = <String>[];
      final prefilled = <String?>[];
      const route = HermesConversationAddress(
        gatewayId: 'gateway',
        rootChannelId: 'root',
        remoteConversationId: 'chat',
      );
      final owner = Object();
      HermesPrompt prompt({bool accepted = false}) => _prompt(
        promptId: accepted && boundary == 'prompt'
            ? '123456.abcdef12'
            : 'abcdef.12345678',
        promptVersion: accepted && boundary == 'version' ? 'v2' : 'v1',
        kind: HermesPromptKind.clarify,
        options: const [
          HermesPromptOption(id: 'c0', label: 'A'),
          HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
        ],
        pending: accepted
            ? null
            : _pending(
                HermesPromptPendingState.submitUnknown,
                optionId: 'other',
                answerId: boundary == 'unmatched_answer'
                    ? 'different'
                    : 'answer',
              ),
        state: accepted ? HermesPromptState.submitted : HermesPromptState.open,
        owner: accepted && boundary == 'owner_evidence'
            ? HermesPromptOwnerEvidence.different
            : HermesPromptOwnerEvidence.matching,
        selectedOptionId: accepted ? 'other' : null,
      );
      Widget app(HermesPrompt value, {bool changed = false}) => _app(
        value,
        promptOwner: changed && boundary == 'owner' ? Object() : owner,
        conversationAddress: changed && boundary == 'route' ? null : route,
        promptLocalMessageId: changed && boundary == 'message' ? 42 : 41,
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitUnknown,
          answerId: 'answer',
        ),
        onSendSelectionText: (text) async {
          sent.add(text);
          return true;
        },
        onOther: prefilled.add,
      );
      await tester.pumpWidget(app(prompt().withPendingAnswer(null)));
      await _type(tester, 'Own answer');
      await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
      await tester.pump();
      await tester.pumpWidget(app(prompt()));
      await tester.pumpWidget(app(prompt(accepted: true), changed: true));
      await tester.pump();
      expect(sent, isEmpty);
      expect(prefilled, isEmpty);
    });
  }

  testWidgets('a refused follow-up cannot prefill a replacement owner', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final sending = Completer<bool>();
    final prefilled = <String?>[];
    final prompt = _prompt(
      kind: HermesPromptKind.clarify,
      options: const [
        HermesPromptOption(id: 'c0', label: 'A'),
        HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
      ],
    );
    Widget app({Object? owner}) => _app(
      prompt,
      promptOwner: owner,
      onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
        answerId: 'answer',
      ),
      onSendSelectionText: (_) => sending.future,
      onOther: prefilled.add,
    );
    await tester.pumpWidget(app());
    await _type(tester, 'Own answer');
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
    await tester.pump();
    await tester.pumpWidget(app(owner: Object()));
    sending.complete(false);
    await tester.pump();
    expect(prefilled, isEmpty);
    expect(logs.join(), contains('event=chat.hermes_prompt_answer.blocked'));
    expect(logs.join(), contains('reason=follow_up_owner_changed'));
    expect(logs.join(), contains('errorCode=hermes_send_refused'));
  });

  testWidgets('follow-up send errors are logged without replaying text', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final prefilled = <String?>[];
    await tester.pumpWidget(
      _app(
        _prompt(
          kind: HermesPromptKind.clarify,
          options: const [
            HermesPromptOption(id: 'c0', label: 'A'),
            HermesPromptOption(
              id: 'other',
              label: '✏️ Other (type your answer)',
            ),
          ],
        ),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
          answerId: 'answer',
        ),
        onSendSelectionText: (_) async => throw StateError('synthetic failure'),
        onOther: prefilled.add,
      ),
    );
    await _type(tester, 'Private own answer');
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
    await tester.pump();
    expect(prefilled, isEmpty);
    expect(logs.join(), contains('event=chat.hermes_prompt_answer.failed'));
    expect(logs.join(), contains('reason=follow_up_failed'));
    expect(logs.join(), contains('errorRuntimeType=StateError'));
    expect(logs.join(), contains('errorCode=operation_invalid_state'));
    expect(logs.join(), isNot(contains('Private own answer')));
  });

  testWidgets('closed approval actions render the neutral disabled outline', (
    tester,
  ) async {
    final prompts = <String, HermesPrompt>{
      'closed': _prompt(state: HermesPromptState.responseWindowClosed),
      'outdated': _prompt(state: HermesPromptState.outdated),
      'submitted': _prompt(state: HermesPromptState.submitted),
      'acknowledged': _prompt(state: HermesPromptState.acknowledged),
      'outcome unknown': _prompt(state: HermesPromptState.outcomeUnknown),
      'owner unknown': _prompt(owner: HermesPromptOwnerEvidence.unknown),
      'different owner': _prompt(owner: HermesPromptOwnerEvidence.different),
      'pending unknown': _prompt(
        pending: _pending(HermesPromptPendingState.submitUnknown),
      ),
      'pending failed': _prompt(
        pending: _pending(HermesPromptPendingState.failed),
      ),
      'restored pending': _prompt(
        pending: _pending(
          HermesPromptPendingState.submitUnknown,
          restored: true,
        ),
      ),
    };
    final mismatches = <String, Object>{};
    for (final theme in [AppTheme.light, AppTheme.dark]) {
      for (final entry in prompts.entries) {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          _app(
            entry.value,
            theme: theme,
            onAnswer: (_, _) async => throw StateError('must remain frozen'),
          ),
        );
        for (final (id, label, glyph) in [
          ('once', 'Allow Once', AppIcons.check),
          ('deny', 'Deny', AppIcons.close),
        ]) {
          final description = '${theme.brightness.name} ${entry.key} $id';
          final action = find.byKey(ValueKey('hermes-prompt-option-$id'));
          expect(tester.widget<ButtonStyleButton>(action).onPressed, isNull);
          expect(
            tester.getSemantics(action),
            matchesSemantics(
              label: label,
              isButton: true,
              hasEnabledState: true,
              isEnabled: false,
              hasTapAction: false,
            ),
            reason: description,
          );

          final material = tester.widget<Material>(
            find.descendant(of: action, matching: find.byType(Material)),
          );
          final text = find.descendant(of: action, matching: find.text(label));
          final icon = find.descendant(
            of: action,
            matching: find.byIcon(glyph),
          );
          final gradients = find.descendant(
            of: action,
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is DecoratedBox &&
                  widget.decoration is BoxDecoration &&
                  (widget.decoration as BoxDecoration).gradient != null,
            ),
          );
          final chroma = tester.element(action).chroma;
          final actual = (
            fill: material.color,
            side: (material.shape! as OutlinedBorder).side,
            label: DefaultTextStyle.of(tester.element(text)).style.color,
            icon: IconTheme.of(tester.element(icon)).color,
            gradientCount: gradients.evaluate().length,
          );
          final expected = (
            fill: Colors.transparent,
            side: BorderSide(color: chroma.borderSubtle),
            label: chroma.textDisabled,
            icon: chroma.textDisabled,
            gradientCount: 0,
          );
          if (actual != expected) {
            mismatches[description] = (expected: expected, actual: actual);
          }
        }
      }
    }
    expect(mismatches, isEmpty);
  });

  testWidgets('every repository terminal owner and pending state is frozen', (
    tester,
  ) async {
    final cases = <(HermesPrompt, String)>[
      (
        _prompt(pending: _pending(HermesPromptPendingState.sending)),
        'Allow Once',
      ),
      (
        _prompt(pending: _pending(HermesPromptPendingState.submitUnknown)),
        'Response not confirmed.',
      ),
      (
        _prompt(pending: _pending(HermesPromptPendingState.failed)),
        'Response could not be submitted.',
      ),
      (
        _prompt(
          pending: _pending(
            HermesPromptPendingState.submitUnknown,
            restored: true,
          ),
        ),
        'This older response will not be sent automatically.',
      ),
      (_prompt(state: HermesPromptState.submitted), 'An answer was received.'),
      (
        _prompt(state: HermesPromptState.acknowledged),
        'An answer was received.',
      ),
      (
        _prompt(state: HermesPromptState.outcomeUnknown),
        'Response not confirmed.',
      ),
      (
        _prompt(state: HermesPromptState.responseWindowClosed),
        'This request is no longer available.',
      ),
      (
        _prompt(state: HermesPromptState.outdated),
        'This request is no longer available.',
      ),
      (
        _prompt(owner: HermesPromptOwnerEvidence.unknown),
        'This request is no longer available.',
      ),
      (
        _prompt(owner: HermesPromptOwnerEvidence.different),
        'This request is no longer available.',
      ),
    ];
    var calls = 0;
    Future<HermesPromptAnswerActionResult> answer(int _, String _) async {
      calls++;
      return const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      );
    }

    for (final entry in cases) {
      await tester.pumpWidget(_app(entry.$1, onAnswer: answer));
      await tester.pump();
      expect(find.text(entry.$2), findsOneWidget);
      final once = find.byKey(const ValueKey('hermes-prompt-option-once'));
      if (entry.$1.pendingAnswer?.state == HermesPromptPendingState.sending) {
        expect(once, findsNothing);
      } else {
        expect(tester.widget<ButtonStyleButton>(once).onPressed, isNull);
      }
    }
    expect(calls, 0);
  });

  testWidgets('no delegation preserves the choice for fresh callback Retry', (
    tester,
  ) async {
    var delegated = 0;
    await tester.pumpWidget(
      _app(
        _prompt(),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
        ),
      ),
    );
    final state = tester.state(find.byType(HermesPromptCard));
    final button = find.byKey(const ValueKey('hermes-prompt-option-once'));
    await tester.tap(button);
    await tester.pump();
    await tester.pumpWidget(_app(_prompt()));
    expect(
      find.text('Hermes could not complete this action right now.'),
      findsOneWidget,
    );
    expect(find.text('This request is no longer available.'), findsNothing);
    expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
    await tester.pumpWidget(
      _app(
        _prompt(),
        onAnswer: (_, _) async {
          delegated++;
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        },
      ),
    );
    expect(
      identical(tester.state(find.byType(HermesPromptCard)), state),
      isTrue,
    );
    expect(delegated, 0);
    expect(button, findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pump();
    expect(delegated, 1);
    expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
  });

  testWidgets('custom no-delegation result with answer identity stays frozen', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _prompt(),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.notAttempted,
          answerId: 'already-prepared',
        ),
      ),
    );
    final button = find.byKey(const ValueKey('hermes-prompt-option-once'));
    await tester.tap(button);
    await tester.pump();
    await tester.pumpWidget(
      _app(
        _prompt(),
        onAnswer: (_, _) async => throw StateError('must remain frozen'),
      ),
    );
    expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
  });

  testWidgets('durable guards supersede a temporary preparation result', (
    tester,
  ) async {
    final cases = <(HermesPrompt, String)>[
      (_prompt(state: HermesPromptState.submitted), 'An answer was received.'),
      (
        _prompt(state: HermesPromptState.outcomeUnknown),
        'Response not confirmed.',
      ),
      (
        _prompt(state: HermesPromptState.responseWindowClosed),
        'This request is no longer available.',
      ),
      (
        _prompt(owner: HermesPromptOwnerEvidence.different),
        'This request is no longer available.',
      ),
      (_prompt(selectedOptionId: 'once'), 'An answer was received.'),
      (
        _prompt(pending: _pending(HermesPromptPendingState.sending)),
        'Allow Once',
      ),
      (
        _prompt(pending: _pending(HermesPromptPendingState.submitUnknown)),
        'Response not confirmed.',
      ),
      (
        _prompt(
          pending: _pending(HermesPromptPendingState.failed, restored: true),
        ),
        'This older response will not be sent automatically.',
      ),
    ];
    var calls = 0;
    Future<HermesPromptAnswerActionResult> answer(int _, String _) async {
      calls++;
      return const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.preparationNotStarted,
      );
    }

    for (final entry in cases) {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_app(_prompt(), onAnswer: answer));
      final button = find.byKey(const ValueKey('hermes-prompt-option-once'));
      await tester.tap(button);
      await tester.pump();
      final callsBefore = calls;
      await tester.pumpWidget(_app(entry.$1, onAnswer: answer));
      expect(find.text(entry.$2), findsOneWidget);
      expect(
        find.text('Hermes could not complete this action right now.'),
        findsNothing,
      );
      if (entry.$1.pendingAnswer?.state == HermesPromptPendingState.sending) {
        expect(button, findsNothing);
      } else {
        expect(tester.widget<ButtonStyleButton>(button).onPressed, isNull);
      }
      expect(calls, callsBefore);
    }
  });

  testWidgets('local unknown failed and unavailable results stay exact', (
    tester,
  ) async {
    final cases = <(HermesPromptAnswerActionState, String)>[
      (HermesPromptAnswerActionState.submitUnknown, 'Response not confirmed.'),
      (
        HermesPromptAnswerActionState.failed,
        'Response could not be submitted.',
      ),
      (
        HermesPromptAnswerActionState.unavailable,
        'This request is no longer available.',
      ),
    ];
    for (final entry in cases) {
      await tester.pumpWidget(
        _app(
          _prompt(),
          promptOwner: Object(),
          onAnswer: (_, _) async =>
              HermesPromptAnswerActionResult(state: entry.$1),
        ),
      );
      await tester.tap(find.text('Allow Once'));
      await tester.pump();
      if (entry.$1 == HermesPromptAnswerActionState.submitUnknown) {
        expect(
          find.byKey(const ValueKey('hermes-prompt-sending')),
          findsOneWidget,
        );
        await tester.pump(const Duration(minutes: 2));
        await tester.pump();
      }
      expect(find.text(entry.$2), findsOneWidget);
    }
  });

  testWidgets('late other completion cannot mutate a changed prompt owner', (
    tester,
  ) async {
    final held = Completer<HermesPromptAnswerActionResult>();
    var oldFocus = 0;
    var newFocus = 0;
    final prompt = _prompt(
      kind: HermesPromptKind.clarify,
      options: const [
        HermesPromptOption(id: 'c0', label: 'A'),
        HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
      ],
    );
    await tester.pumpWidget(
      _app(prompt, onAnswer: (_, _) => held.future, onOther: (_) => oldFocus++),
    );
    await _type(tester, 'Own answer');
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
    await tester.pump();
    await tester.pumpWidget(
      _app(
        prompt,
        promptOwner: Object(),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
        onOther: (_) => newFocus++,
      ),
    );
    held.complete(
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      ),
    );
    await tester.pump();

    expect(oldFocus, 0);
    expect(newFocus, 0);
    expect(
      find.text(
        "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat.",
      ),
      findsNothing,
    );
  });

  testWidgets('Send stays disabled until at least one box is checked', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B']),
        onAnswer: (_, _) async => throw StateError('must not answer'),
      ),
    );

    expect(tester.widget<ButtonStyleButton>(_multiSend()).onPressed, isNull);
    await _check(tester, 'c0');
    expect(tester.widget<ButtonStyleButton>(_multiSend()).onPressed, isNotNull);
    await _check(tester, 'c0');
    expect(tester.widget<ButtonStyleButton>(_multiSend()).onPressed, isNull);
  });

  testWidgets('a clarify offers tick boxes and Send without any extra tap', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B', 'C']),
        onAnswer: (_, _) async => throw StateError('must not answer'),
        onSendSelectionText: (_) async => throw StateError('must not send'),
      ),
    );

    for (final optionId in const ['c0', 'c1', 'c2']) {
      expect(_checkRow(optionId), findsOneWidget);
      expect(
        find.byKey(ValueKey('hermes-prompt-option-$optionId')),
        findsNothing,
      );
    }
    expect(_multiSend(), findsOneWidget);
    expect(tester.widget<ButtonStyleButton>(_multiSend()).onPressed, isNull);

    await _check(tester, 'c0');
    expect(tester.widget<ButtonStyleButton>(_multiSend()).onPressed, isNotNull);
    expect(
      find.text(
        "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat.",
      ),
      findsNothing,
    );
  });

  testWidgets('answered tick boxes stay visible, ticked and disabled', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B', 'C']),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
        onOther: (_) {},
        onSendSelectionText: (_) async => true,
      ),
    );

    await _check(tester, 'c0');
    await _check(tester, 'c2');
    await tester.tap(_multiSend());
    await tester.pump();

    expect(_box(tester, 'c0').value, isTrue);
    expect(_box(tester, 'c2').value, isTrue);
    expect(_box(tester, 'c1').value, isFalse);
    for (final optionId in const ['c0', 'c1', 'c2']) {
      expect(_box(tester, optionId).onChanged, isNull, reason: optionId);
    }
    expect(tester.widget<ButtonStyleButton>(_multiSend()).onPressed, isNull);

    // A closed response window must not collapse what the user sent.
    await tester.pumpWidget(
      _app(
        _clarify(const [
          'A',
          'B',
          'C',
        ], state: HermesPromptState.responseWindowClosed),
      ),
    );
    await tester.pump();
    expect(_checkRow('c0'), findsOneWidget);
    expect(_box(tester, 'c0').value, isTrue);
  });

  testWidgets('a tick row never costs a tile-sized band of empty space', (
    tester,
  ) async {
    // The reported card was a scrolling wall of four options: CheckboxListTile
    // pads a one-line label out to a full tile and the card left a gap after
    // every row, so the question read as four detached controls. Each bound
    // below is violated by that rendering and met by this one.
    for (final scale in const [1.0, 2.0]) {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        _app(
          _clarify(const ['A', 'B']),
          textScale: scale,
          onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          ),
        ),
      );
      for (final optionId in const ['c0', 'c1']) {
        final height = tester.getSize(_checkRow(optionId)).height;
        expect(height, greaterThanOrEqualTo(44), reason: '$optionId @$scale');
        expect(
          height,
          lessThanOrEqualTo(scale == 1.0 ? 48 : 52),
          reason: '$optionId @$scale',
        );
      }
      final gap =
          tester.getRect(_checkRow('c1')).top -
          tester.getRect(_checkRow('c0')).bottom;
      expect(gap, lessThanOrEqualTo(6), reason: 'rows must read as one list');
      expect(gap, greaterThan(0), reason: 'rows must not touch');
    }
  });

  testWidgets('each checkbox row is labelled, toggled and tappable', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B']),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      ),
    );

    for (final optionId in const ['c0', 'c1']) {
      expect(
        tester.getSemantics(_checkRow(optionId)).label,
        contains(optionId == 'c0' ? 'A' : 'B'),
      );
      expect(
        tester.getSemantics(_checkRow(optionId)).flagsCollection.isToggled,
        Tristate.isFalse,
      );
      expect(
        tester.getSize(_checkRow(optionId)).height,
        greaterThanOrEqualTo(44),
        reason: optionId,
      );
    }
    await _check(tester, 'c0');
    expect(
      tester.getSemantics(_checkRow('c0')).flagsCollection.isToggled,
      Tristate.isTrue,
    );
    expect(
      tester.getSemantics(_checkRow('c1')).flagsCollection.isToggled,
      Tristate.isFalse,
    );
    handle.dispose();
  });

  testWidgets('a tick-box clarify replaces the Other button with a field', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B', 'C']),
        onAnswer: (_, _) async => throw StateError('must not answer'),
      ),
    );

    expect(_ownAnswer(), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-prompt-option-other')),
      findsNothing,
    );
    expect(find.text('Other (type your answer)'), findsNothing);
    expect(find.text('Your own answer'), findsWidgets);
  });

  testWidgets('the IME action on the field never submits the answer', (
    tester,
  ) async {
    var answers = 0;
    var sends = 0;
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B', 'C']),
        onAnswer: (_, _) async {
          answers++;
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        },
        onOther: (_) {},
        onSendSelectionText: (_) async {
          sends++;
          return true;
        },
      ),
    );

    await tester.tap(_ownAnswer());
    await tester.pump();
    await _type(tester, 'half a thought');
    expect(
      tester.widget<TextField>(_ownAnswer()).textInputAction,
      TextInputAction.newline,
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();

    expect(answers, 0);
    expect(sends, 0);
  });

  testWidgets('a sent own answer stays readable after the card is answered', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _clarify(const ['A', 'B', 'C']),
        onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
        onOther: (_) {},
        onSendSelectionText: (_) async => true,
      ),
    );

    await _check(tester, 'c0');
    await _type(tester, 'my idea');
    await tester.tap(_multiSend());
    await tester.pump();

    expect(_ownAnswer(), findsOneWidget);
    expect(tester.widget<TextField>(_ownAnswer()).enabled, isFalse);
    expect(tester.widget<TextField>(_ownAnswer()).controller?.text, 'my idea');
  });

  for (final multiSelect in const [false, true]) {
    testWidgets('a native own answer naming one option answers that option '
        '(multiSelect=$multiSelect)', (tester) async {
      final answers = <(String, String?)>[];
      Future<void> send(String text) async {
        await tester.pumpWidget(
          _app(
            _prompt(
              multiSelect: multiSelect,
              kind: HermesPromptKind.clarify,
              options: [
                ..._options(const ['A', 'B', 'C']),
                const HermesPromptOption(id: 'other', label: 'Other'),
              ],
              promptId: 'abcdef.${12345678 + answers.length}',
            ),
            onAnswer: (_, optionId) async {
              answers.add((optionId, hermesShownAnswerText));
              return const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.submitted,
              );
            },
          ),
        );
        await _type(tester, text);
        if (multiSelect) {
          await tester.tap(_multiSend());
        } else {
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        }
        await tester.pump();
        await tester.pumpWidget(const SizedBox.shrink());
      }

      await send('2');
      await send('7');
      expect(
        answers,
        multiSelect
            ? const [('other', '["B"]'), ('other', '["7"]')]
            : const [('c1', null), ('other', '7')],
      );
    });
  }

  testWidgets('an approval prompt never gets tick boxes and stays one tap', (
    tester,
  ) async {
    final answered = <String>[];
    await tester.pumpWidget(
      _app(
        _prompt(),
        onAnswer: (_, option) async {
          answered.add(option);
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          );
        },
      ),
    );
    expect(find.byType(Checkbox), findsNothing);
    expect(_multiSend(), findsNothing);
    expect(_ownAnswer(), findsNothing);
    expect(_checkRow('once'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('hermes-prompt-option-once')));
    await tester.pump();
    expect(answered, <String>['once']);
  });
}
