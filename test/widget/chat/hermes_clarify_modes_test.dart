// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Tristate;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/domain/hermes_tool_activity.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_tool_activity_bubble.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../helpers/test_app.dart';

final _owner = Object();
HermesPrompt _prompt(
  bool? multi, {
  HermesPromptState state = HermesPromptState.open,
  String? selected,
}) => HermesPrompt(
  body: 'PRIVATE_QUESTION',
  promptId: 'abcdef.12345678',
  promptVersion: multi == null ? null : 'a' * 64,
  multiSelect: multi,
  kind: HermesPromptKind.clarify,
  options: const [
    HermesPromptOption(id: 'c0', label: 'Blue (Recommended)'),
    HermesPromptOption(id: 'c1', label: 'Green'),
    HermesPromptOption(id: 'other', label: '✏️ Other (type your answer)'),
  ],
  state: state,
  ownerEvidence: HermesPromptOwnerEvidence.matching,
  selectedOptionId: selected,
);
Widget _app(
  HermesPrompt prompt,
  HermesPromptAnswerCallback answer, {
  HermesPromptOtherCallback? other,
  HermesPromptSendTextCallback? send,
  ThemeData? theme,
}) => createTestApp(
  overrides: const [],
  theme: theme,
  child: Scaffold(
    body: HermesPromptCard(
      promptLocalMessageId: 1,
      promptOwner: _owner,
      prompt: prompt,
      onAnswer: answer,
      onOtherSubmitted: other,
      onSendSelectionText: send,
    ),
  ),
);
Finder _option(String id) => find.byKey(ValueKey('hermes-prompt-option-$id'));
Finder _send() => find.byKey(const ValueKey('hermes-prompt-multi-send'));
Finder _ownSend() => find.byKey(const ValueKey('hermes-prompt-own-send'));
Finder _own() => find.byKey(const ValueKey('hermes-prompt-own-answer'));
Finder _check(String id) => find.byKey(ValueKey('hermes-prompt-check-$id'));

void main() {
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);
  final late = find.byKey(const ValueKey('hermes-prompt-send-as-new-message'));
  const closedText = 'Hermes is no longer waiting for this answer.';
  const replyText =
      '$closedText Reply in the chat if you still want to answer.';
  const unconfirmed =
      "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat.";
  Future<HermesPromptAnswerActionResult> accepted(int _, String option) async =>
      const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitted,
      );

  for (final multi in [false, true]) {
    testWidgets('native closure keeps active draft focus multi=$multi', (
      tester,
    ) async {
      await tester.pumpWidget(_app(_prompt(multi), accepted));
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      final editable = find.descendant(
        of: _own(),
        matching: find.byType(EditableText),
      );
      final before = tester.state<EditableTextState>(editable);
      expect(before.widget.focusNode.hasFocus, isTrue);
      await tester.pumpWidget(
        _app(
          _prompt(multi, state: HermesPromptState.responseWindowClosed),
          accepted,
        ),
      );
      await tester.pump();
      final after = tester.state<EditableTextState>(editable);
      expect(after.widget.controller.text, 'PRIVATE_DRAFT');
      expect(after.widget.focusNode.hasFocus, isTrue);
      expect(after, same(before));
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: 'PRIVATE_DRAFT continued'),
      );
      await tester.pump();
      expect(after.widget.controller.text, 'PRIVATE_DRAFT continued');
    });
  }

  for (final state in [
    HermesPromptState.responseWindowClosed,
    HermesPromptState.outdated,
  ]) {
    for (final multi in [false, true]) {
      testWidgets(
        'native $state multi=$multi preserves draft for explicit new message only',
        (tester) async {
          final sent = <String>[];
          var answers = 0;
          Future<HermesPromptAnswerActionResult> answer(
            int _,
            String option,
          ) async {
            answers++;
            return accepted(0, option);
          }

          Future<bool> send(String text) async {
            sent.add(text);
            return true;
          }

          await tester.pumpWidget(_app(_prompt(multi), answer, send: send));
          if (multi) await tester.tap(_check('c1'));
          await tester.enterText(_own(), 'PRIVATE_DRAFT');
          await tester.pumpWidget(
            _app(_prompt(multi, state: state), answer, send: send),
          );
          await tester.pump();
          expect(find.text(closedText), findsOneWidget);
          expect(_send(), findsNothing);
          expect(_ownSend(), findsNothing);
          expect(tester.widget<TextField>(_own()).enabled, isTrue);
          expect(
            tester.widget<TextField>(_own()).textInputAction,
            TextInputAction.newline,
          );
          expect(tester.widget<TextField>(_own()).onSubmitted, isNull);
          await tester.tap(_own());
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
          await tester.pump();
          expect(sent, isEmpty);
          expect(answers, 0);
          expect(late, findsOneWidget);
          await tester.tap(late);
          await tester.pumpAndSettle();
          expect(sent, [multi ? 'Green, PRIVATE_DRAFT' : 'PRIVATE_DRAFT']);
          expect(find.text('Sent as a new message.'), findsOneWidget);
          expect(_own(), findsNothing);
          expect(late, findsNothing);
        },
      );
    }
  }
  testWidgets(
    'native closed with no draft hides selection and offers chat reply',
    (tester) async {
      await tester.pumpWidget(
        _app(
          _prompt(true, state: HermesPromptState.responseWindowClosed),
          accepted,
        ),
      );
      expect(find.text(replyText), findsOneWidget);
      expect(_send(), findsNothing);
      expect(_own(), findsNothing);
      expect(late, findsNothing);
    },
  );
  testWidgets(
    'clearing closed draft changes footer and removes new message action',
    (tester) async {
      await tester.pumpWidget(_app(_prompt(false), accepted));
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      await tester.pumpWidget(
        _app(_prompt(false, state: HermesPromptState.outdated), accepted),
      );
      await tester.enterText(_own(), '');
      await tester.pump();
      expect(find.text(replyText), findsOneWidget);
      expect(late, findsNothing);
      expect(_own(), findsNothing);
    },
  );
  testWidgets(
    'clearing draft after failed new message removes failure footer',
    (tester) async {
      await tester.pumpWidget(_app(_prompt(false), accepted));
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      await tester.pumpWidget(
        _app(
          _prompt(false, state: HermesPromptState.outdated),
          accepted,
          send: (_) async => false,
        ),
      );
      await tester.tap(late);
      await tester.pumpAndSettle();
      expect(find.text('Not sent. Your text is still here.'), findsOneWidget);
      expect(logs.join(), contains('late_draft_send_refused'));
      await tester.enterText(_own(), '');
      await tester.pump();
      expect(find.text('Not sent. Your text is still here.'), findsNothing);
      expect(find.text(replyText), findsOneWidget);
      expect(late, findsNothing);
      expect(_own(), findsNothing);
    },
  );
  for (final outcome in ['false', 'throw', 'null']) {
    testWidgets(
      'new message $outcome keeps draft and records count only failure',
      (tester) async {
        var prefilled = 0;
        final send = outcome == 'null'
            ? null
            : (String text) async {
                if (outcome == 'throw') throw StateError('PRIVATE_FAILURE');
                return false;
              };
        await tester.pumpWidget(_app(_prompt(false), accepted));
        await tester.enterText(_own(), 'PRIVATE_DRAFT');
        await tester.pumpWidget(
          _app(
            _prompt(false, state: HermesPromptState.outdated),
            accepted,
            send: send,
            other: (_) => prefilled++,
          ),
        );
        await tester.tap(late);
        await tester.pumpAndSettle();
        expect(find.text('Not sent. Your text is still here.'), findsOneWidget);
        expect(
          tester.widget<TextField>(_own()).controller!.text,
          'PRIVATE_DRAFT',
        );
        expect(tester.widget<TextField>(_own()).enabled, isTrue);
        expect(prefilled, 0);
        final events = logs.where((s) => s.contains('late_draft_')).join();
        expect(events, contains('event=chat.hermes_prompt_answer.started'));
        expect(events, contains('late_draft_send_started'));
        expect(events, contains('event=chat.hermes_prompt_answer.failed'));
        expect(events, contains('late_draft_send_refused'));
        expect(events, contains('draftParts=1'));
        expect(events, isNot(contains('PRIVATE_')));
        expect(events, isNot(contains('Blue')));
        expect(events, isNot(contains('Green')));
      },
    );
  }
  testWidgets(
    'new message double tap sends once in option order and exposes busy semantics',
    (tester) async {
      final semantics = tester.ensureSemantics();

      final held = Completer<bool>();
      final sent = <String>[];
      var prefilled = 0;
      Future<bool> send(String text) {
        sent.add(text);
        return held.future;
      }

      await tester.pumpWidget(_app(_prompt(true), accepted));
      await tester.tap(_check('c1'));
      await tester.tap(_check('c0'));
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      await tester.pumpWidget(
        _app(
          _prompt(true, state: HermesPromptState.outdated),
          accepted,
          send: send,
          other: (_) => prefilled++,
        ),
      );
      expect(tester.getSize(late).height, greaterThanOrEqualTo(44));
      expect(find.bySemanticsLabel('Your own answer'), findsOneWidget);
      expect(
        tester
            .getSemantics(find.text(closedText))
            .getSemanticsData()
            .flagsCollection
            .isLiveRegion,
        isTrue,
      );
      await tester.tap(late);
      await tester.tap(late);
      await tester.pump();
      expect(sent, ['Blue, Green, PRIVATE_DRAFT']);
      expect(tester.widget<TextField>(_own()).enabled, isFalse);
      final node = tester.getSemantics(late).getSemanticsData();
      expect(node.flagsCollection.isButton, isTrue);
      expect(node.flagsCollection.isEnabled == Tristate.isTrue, isFalse);
      held.complete(true);
      await tester.pumpAndSettle();
      expect(prefilled, 0);
      final events = logs.where((s) => s.contains('late_draft_')).join();
      expect(events, contains('late_draft_sent'));
      expect(events, contains('draftParts=3'));
      expect(events, isNot(contains('PRIVATE_')));
      expect(events, isNot(contains('Blue')));
      expect(events, isNot(contains('Green')));
      semantics.dispose();
    },
  );
  testWidgets(
    'racing native unavailable keeps editable draft and closed footer',
    (tester) async {
      final held = Completer<HermesPromptAnswerActionResult>();
      await tester.pumpWidget(_app(_prompt(false), (_, _) => held.future));
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      await tester.pump();
      await tester.tap(_ownSend());
      held.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.unavailable,
          reason: 'native_request_unavailable',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text(closedText), findsOneWidget);
      expect(find.text('Response not confirmed.'), findsNothing);
      expect(late, findsOneWidget);
      expect(tester.widget<TextField>(_own()).enabled, isTrue);
    },
  );
  testWidgets('relay stale tap keeps option check while ack uses send', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Column(
            children: [
              HermesPromptCard(
                promptLocalMessageId: 1,
                promptOwner: _owner,
                prompt: _prompt(null),
                onAnswer: accepted,
              ),
              const HermesLifecycleAckLine(
                ack: HermesLifecycleAck(
                  kind: HermesLifecycleAckKind.choice,
                  text: 'Green',
                ),
              ),
              const HermesLifecycleAckLine(
                ack: HermesLifecycleAck(
                  kind: HermesLifecycleAckKind.approved,
                  text: 'Approved',
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.tap(_option('c1'));
    await tester.pumpAndSettle();
    expect(find.text(unconfirmed), findsOneWidget);
    expect(find.textContaining('submitted', findRichText: true), findsNothing);
    expect(
      find.descendant(of: _option('c1'), matching: find.byIcon(AppIcons.check)),
      findsOneWidget,
    );
    final ack = find.byWidgetPredicate(
      (w) =>
          w is HermesLifecycleAckLine &&
          w.ack.kind == HermesLifecycleAckKind.choice,
    );
    expect(
      find.descendant(of: ack, matching: find.byIcon(AppIcons.send)),
      findsOneWidget,
    );
    expect(
      find.descendant(of: ack, matching: find.byIcon(AppIcons.checkCircle)),
      findsNothing,
    );
    final approved = find.byWidgetPredicate(
      (w) =>
          w is HermesLifecycleAckLine &&
          w.ack.kind == HermesLifecycleAckKind.approved,
    );
    expect(
      find.descendant(
        of: approved,
        matching: find.byIcon(AppIcons.checkCircle),
      ),
      findsOneWidget,
    );
    expect(late, findsNothing);
  });
  testWidgets(
    'relay follow up shows sending then truthful unconfirmed footer',
    (tester) async {
      final held = Completer<bool>();
      await tester.pumpWidget(
        _app(_prompt(null), accepted, send: (_) => held.future),
      );
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      await tester.pump();
      await tester.tap(_ownSend());
      await tester.pump();
      expect(find.text('Sending...'), findsOneWidget);
      held.complete(true);
      await tester.pumpAndSettle();
      expect(find.text(unconfirmed), findsOneWidget);
      expect(tester.widget<TextField>(_own()).enabled, isFalse);
    },
  );
  testWidgets(
    'refused relay follow-up keeps card text and prefills composer without draft action',
    (tester) async {
      final composer = TextEditingController();
      addTearDown(composer.dispose);
      await tester.pumpWidget(
        _app(
          _prompt(null),
          accepted,
          send: (_) async => false,
          other: (text) => composer.text = text ?? '',
        ),
      );
      await tester.enterText(_own(), 'PRIVATE_DRAFT');
      await tester.pump();
      await tester.tap(_ownSend());
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(_own()).controller!.text,
        'PRIVATE_DRAFT',
      );
      expect(late, findsNothing);
      expect(composer.text, 'PRIVATE_DRAFT');
      expect(find.text('Not sent. Your text is still here.'), findsOneWidget);
      expect(logs.join(), contains('reason=follow_up_prefilled'));
    },
  );
  testWidgets('late draft send disconnects text input until true result', (
    tester,
  ) async {
    final held = Completer<bool>();
    final sent = <String>[];
    await tester.pumpWidget(_app(_prompt(false), accepted));
    await tester.enterText(_own(), 'PRIVATE_DRAFT');
    await tester.pumpWidget(
      _app(
        _prompt(false, state: HermesPromptState.outdated),
        accepted,
        send: (text) {
          sent.add(text);
          return held.future;
        },
      ),
    );
    await tester.tap(_own());
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);
    await tester.tap(late);
    await tester.pump();
    expect(tester.widget<TextField>(_own()).enabled, isFalse);
    expect(tester.testTextInput.isVisible, isFalse);
    // A disabled field has no IME connection through which more text can arrive.
    await tester.tap(_own());
    tester.testTextInput.enterText('PRIVATE_DRAFT typed while sending');
    await tester.pump();
    expect(tester.testTextInput.isVisible, isFalse);
    expect(tester.widget<TextField>(_own()).controller!.text, 'PRIVATE_DRAFT');
    held.complete(true);
    await tester.pumpAndSettle();
    expect(sent, ['PRIVATE_DRAFT']);
    expect(_own(), findsNothing);
  });
  testWidgets('relay Sent record has no send arrow', (tester) async {
    final sent = <String>[];
    var answers = 0;
    await tester.pumpWidget(
      _app(
        _prompt(null),
        (id, option) {
          answers++;
          return accepted(id, option);
        },
        send: (text) async {
          sent.add(text);
          return true;
        },
      ),
    );
    await tester.enterText(_own(), 'PRIVATE_DRAFT');
    await tester.pump();
    await tester.tap(_ownSend());
    await tester.pumpAndSettle();
    expect(find.text(unconfirmed), findsOneWidget);
    expect(tester.widget<TextField>(_own()).controller!.text, 'PRIVATE_DRAFT');
    expect(_ownSend(), findsNothing);
    expect(answers, 1);
    expect(sent, ['PRIVATE_DRAFT']);
    expect(tester.widget<TextField>(_own()).enabled, isFalse);
    expect(late, findsNothing);
  });
  for (final multi in [null, false]) {
    testWidgets('open multi=$multi never expires by local clock', (
      tester,
    ) async {
      await tester.pumpWidget(_app(_prompt(multi), accepted));
      await tester.pump(const Duration(seconds: 90));
      expect(tester.widget<TextField>(_own()).enabled, isTrue);
      await tester.pump(const Duration(seconds: 3600));
      expect(tester.widget<TextField>(_own()).enabled, isTrue);
      expect(late, findsNothing);
    });
  }
  for (final brightness in Brightness.values) {
    for (final multi in [null, false]) {
      testWidgets(
        'own send uses theme disabled colour multi=$multi ${brightness.name}',
        (tester) async {
          await tester.pumpWidget(
            _app(
              _prompt(multi),
              (_, _) async => const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.submitted,
              ),
              theme: AppTheme.fromSeed(Colors.blue, brightness),
            ),
          );
          final context = tester.element(_own());
          final disabledColour = Theme.of(context)
              .iconButtonTheme
              .style!
              .foregroundColor!
              .resolve({WidgetState.disabled});
          final foreground = context.chroma.textPrimary;
          final icon = find.descendant(
            of: _ownSend(),
            matching: find.byType(Icon),
          );
          Color? renderedColour() => IconTheme.of(tester.element(icon)).color;
          expect(disabledColour, isNot(foreground));
          expect(renderedColour(), disabledColour);
          await tester.enterText(_own(), '   ');
          await tester.pumpAndSettle();
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNull);
          expect(renderedColour(), disabledColour);
          await tester.enterText(_own(), 'Own answer');
          await tester.pumpAndSettle();
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNotNull);
          expect(renderedColour(), foreground);
          await tester.enterText(_own(), '');
          await tester.pumpAndSettle();
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNull);
          expect(renderedColour(), disabledColour);
        },
      );
    }
  }
  for (final multi in [null, false]) {
    testWidgets(
      'clarify multi=$multi answers on one tap and retains its sent choice',
      (tester) async {
        final held = Completer<HermesPromptAnswerActionResult>();
        final sent = <String>[];
        await tester.pumpWidget(
          _app(_prompt(multi), (_, option) {
            sent.add(option);
            return held.future;
          }),
        );
        expect(find.byType(Checkbox), findsNothing);
        expect(_send(), findsNothing);
        expect(find.text('Send selection'), findsNothing);
        expect(_own(), findsOneWidget);
        await tester.tap(_option('c1'));
        await tester.pump();
        expect(sent, ['c1']);
        expect(
          find.descendant(
            of: _option('c1'),
            matching: find.byIcon(AppIcons.check),
          ),
          findsOneWidget,
        );
        expect(
          tester.widget<ButtonStyleButton>(_option('c1')).onPressed,
          isNull,
        );
        held.complete(
          const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitted,
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(
            multi == null
                ? "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat."
                : 'Response not confirmed.',
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: _option('c1'),
            matching: find.byIcon(AppIcons.check),
          ),
          findsOneWidget,
        );
        expect(
          logs.join(),
          contains('event=chat.hermes_prompt_answer.started'),
        );
        expect(logs.join(), contains('event=chat.hermes_prompt_mode.observed'));
      },
    );
  }
  for (final multi in [null, false]) {
    for (final action in ['tap', 'Enter', 'IME send']) {
      testWidgets('one-tap multi=$multi own answer sends via $action', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        try {
          final held = Completer<HermesPromptAnswerActionResult>();
          final answers = <String>[];
          final followUps = <String>[];
          String? nativeText;
          await tester.pumpWidget(
            _app(
              _prompt(multi),
              (_, option) {
                answers.add(option);
                nativeText = hermesShownAnswerText;
                return held.future;
              },
              send: (text) async {
                followUps.add(text);
                return true;
              },
            ),
          );
          final label = AppLocalizations.of(
            tester.element(_own()),
          )!.sendMessage;
          expect(_send(), findsNothing);
          expect(find.text('Send selection'), findsNothing);
          expect(find.byTooltip(label), findsOneWidget);
          expect(find.bySemanticsLabel(label), findsOneWidget);
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNull);
          expect(tester.getSize(_ownSend()).width, greaterThanOrEqualTo(44));
          expect(tester.getSize(_ownSend()).height, greaterThanOrEqualTo(44));
          expect(
            find.descendant(
              of: _ownSend(),
              matching: find.byIcon(AppIcons.arrowUpward),
            ),
            findsOneWidget,
          );
          expect(
            tester.widget<TextField>(_own()).textInputAction,
            TextInputAction.send,
          );
          await tester.enterText(_own(), '  \n  ');
          await tester.pump();
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNull);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.testTextInput.receiveAction(TextInputAction.send);
          await tester.pump();
          expect(answers, isEmpty);
          await tester.enterText(_own(), '  own answer  ');
          await tester.pump();
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNotNull);
          switch (action) {
            case 'tap':
              await tester.tap(_ownSend());
            case 'Enter':
              await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            case 'IME send':
              await tester.testTextInput.receiveAction(TextInputAction.send);
          }
          await tester.pump();
          expect(answers, ['other']);
          expect(nativeText, multi == null ? isNull : 'own answer');
          expect(followUps, isEmpty);
          expect(find.text('Loading...'), findsOneWidget);
          expect(tester.widget<TextField>(_own()).enabled, isFalse);
          expect(tester.widget<IconButton>(_ownSend()).onPressed, isNull);
          await tester.tapAt(tester.getCenter(_ownSend()));
          await tester.pump();
          expect(answers, ['other']);
          held.complete(
            const HermesPromptAnswerActionResult(
              state: HermesPromptAnswerActionState.submitted,
            ),
          );
          await tester.pumpAndSettle();
          expect(followUps, multi == null ? ['own answer'] : isEmpty);
          expect(
            find.text(
              multi == null
                  ? "Sent. Hermes can't confirm it arrived in time. If nothing happens, reply in the chat."
                  : 'Response not confirmed.',
            ),
            findsOneWidget,
          );
          if (multi == null) {
            expect(_ownSend(), findsNothing);
          } else {
            expect(tester.widget<IconButton>(_ownSend()).onPressed, isNull);
          }
          expect(
            logs.join(),
            contains('event=chat.hermes_prompt_answer.started'),
          );
          expect(
            logs.join(),
            contains(
              multi == null
                  ? 'event=chat.hermes_prompt_answer.ok'
                  : 'event=chat.hermes_prompt_answer.degraded',
            ),
          );
          expect(logs.join(), isNot(contains('own answer')));
        } finally {
          semantics.dispose();
        }
      });
    }
  }
  testWidgets(
    'native multi-select sends stock JSON including typed text on the exact request',
    (tester) async {
      final answers = <String>[];
      final ordinary = <String?>[];
      await tester.pumpWidget(
        _app(
          _prompt(true),
          (_, option) async {
            expect(option, 'other');
            answers.add(hermesShownAnswerText!);
            expect(hermesShownPrompt!.multiSelect, isTrue);
            return const HermesPromptAnswerActionResult(
              state: HermesPromptAnswerActionState.submitUnknown,
              reason: 'native_settlement_pending',
            );
          },
          other: ordinary.add,
          send: (text) async {
            ordinary.add(text);
            return true;
          },
        ),
      );
      expect(find.byType(Checkbox), findsNWidgets(2));
      expect(find.text('Send selection'), findsOneWidget);
      expect(_ownSend(), findsNothing);
      expect(tester.widget<ButtonStyleButton>(_send()).onPressed, isNull);
      await tester.tap(_check('c0'));
      await tester.tap(_check('c1'));
      await tester.enterText(_own(), '  own, 2  ');
      await tester.pump();
      final gesture = await tester.startGesture(tester.getCenter(_send()));
      await tester.pump(const Duration(milliseconds: 160));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(answers, ['["Blue","Green","own, 2"]']);
      expect(jsonDecode(answers.single), ['Blue', 'Green', 'own, 2']);
      expect(ordinary, isEmpty);
      expect(find.text('Response not confirmed.'), findsOneWidget);
      expect(logs.join(), contains('reason=native_settlement_pending'));
      expect(
        logs.join(),
        contains('errorCode=hermes_prompt_settlement_pending'),
      );
      expect(
        logs.join(),
        isNot(contains('event=chat.hermes_prompt_answer.timed_out')),
      );
      expect(logs.join(), isNot(contains('own, 2')));
      expect(logs.join(), isNot(contains('PRIVATE_QUESTION')));
    },
  );
  testWidgets(
    'native multi-select preserves stock tap order rather than option order',
    (tester) async {
      String? text;
      await tester.pumpWidget(
        _app(_prompt(true), (_, _) async {
          text = hermesShownAnswerText;
          return const HermesPromptAnswerActionResult(
            state: HermesPromptAnswerActionState.submitUnknown,
            reason: 'native_settlement_pending',
          );
        }),
      );
      await tester.tap(_check('c1'));
      await tester.tap(_check('c0'));
      await tester.pump();
      await tester.tap(_send());
      await tester.pumpAndSettle();
      expect(text, '["Green","Blue"]');
    },
  );
  testWidgets(
    'native settlement before the queue callback logs the confirmed result',
    (tester) async {
      final held = Completer<HermesPromptAnswerActionResult>();
      Future<HermesPromptAnswerActionResult> answer(int _, String _) =>
          held.future;
      await tester.pumpWidget(_app(_prompt(false), answer));
      await tester.tap(_option('c0'));
      await tester.pump();
      await tester.pumpWidget(
        _app(
          _prompt(false, state: HermesPromptState.acknowledged, selected: 'c0'),
          answer,
        ),
      );
      held.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitUnknown,
          reason: 'native_settlement_pending',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('An answer was received.'), findsOneWidget);
      expect(logs.last, contains('event=chat.hermes_prompt_answer.ok'));
      expect(logs.last, contains('reason=native_resolved'));
    },
  );
  for (final multi in [false, true]) {
    testWidgets(
      'native own text multi=$multi never invokes ordinary-message callbacks',
      (tester) async {
        String? text;
        var ordinary = 0;
        await tester.pumpWidget(
          _app(
            _prompt(multi),
            (_, option) async {
              expect(option, 'other');
              text = hermesShownAnswerText;
              return const HermesPromptAnswerActionResult(
                state: HermesPromptAnswerActionState.submitted,
              );
            },
            other: (_) => ordinary++,
            send: (_) async {
              ordinary++;
              return true;
            },
          ),
        );
        await tester.enterText(_own(), '  2, own answer  ');
        await tester.pump();
        await tester.tap(multi ? _send() : _ownSend());
        await tester.pumpAndSettle();
        expect(text, multi ? '["2, own answer"]' : '2, own answer');
        expect(ordinary, 0);
      },
    );
  }
  for (final state in [
    HermesPromptAnswerActionState.submitted,
    HermesPromptAnswerActionState.submitUnknown,
    HermesPromptAnswerActionState.unavailable,
    HermesPromptAnswerActionState.failed,
  ]) {
    testWidgets('stock relay Other follow-up respects admission $state', (
      tester,
    ) async {
      final order = <String>[];
      await tester.pumpWidget(
        _app(
          _prompt(null),
          (_, option) async {
            expect(hermesShownAnswerText, isNull);
            order.add(option);
            return HermesPromptAnswerActionResult(state: state);
          },
          other: (text) => order.add('prefill:$text'),
          send: (text) async {
            order.add('text:$text');
            return true;
          },
        ),
      );
      await tester.enterText(_own(), 'own answer');
      await tester.pump();
      await tester.tap(_ownSend());
      await tester.pumpAndSettle();
      expect(
        order,
        state == HermesPromptAnswerActionState.submitted
            ? ['other', 'text:own answer']
            : ['other'],
      );
    });
  }
  for (final row in [
    (HermesPromptAnswerActionState.unavailable, replyText, 'degraded'),
    (
      HermesPromptAnswerActionState.submitUnknown,
      'Response not confirmed.',
      'timed_out',
    ),
    (
      HermesPromptAnswerActionState.failed,
      'Response could not be submitted.',
      'degraded',
    ),
  ]) {
    testWidgets('native local outcome ${row.$1} is honest and logged', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          _prompt(false),
          (_, _) async => HermesPromptAnswerActionResult(state: row.$1),
        ),
      );
      await tester.tap(_option('c0'));
      await tester.pumpAndSettle();
      expect(find.text(row.$2), findsOneWidget);
      expect(logs.join(), contains('event=chat.hermes_prompt_answer.started'));
      expect(
        logs.join(),
        contains('event=chat.hermes_prompt_answer.${row.$3}'),
      );
      expect(logs.join(), contains('errorCode='));
      expect(logs.join(), contains('reason='));
    });
  }
  for (final row in [
    (HermesPromptState.acknowledged, 'An answer was received.', 'ok'),
    (HermesPromptState.responseWindowClosed, replyText, 'degraded'),
    (HermesPromptState.outdated, replyText, 'degraded'),
    (HermesPromptState.outcomeUnknown, 'Response not confirmed.', 'degraded'),
  ]) {
    testWidgets(
      'native settlement ${row.$1} wins over a local admission result',
      (tester) async {
        Future<HermesPromptAnswerActionResult> answer(int _, String _) async =>
            const HermesPromptAnswerActionResult(
              state: HermesPromptAnswerActionState.submitted,
            );
        await tester.pumpWidget(_app(_prompt(false), answer));
        await tester.tap(_option('c0'));
        await tester.pumpAndSettle();
        await tester.pumpWidget(
          _app(
            _prompt(
              false,
              state: row.$1,
              selected: row.$1 == HermesPromptState.acknowledged ? 'c0' : null,
            ),
            answer,
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text(row.$2), findsOneWidget);
        expect(
          logs.join(),
          contains(
            'reason=native_settlement_${row.$1.name.replaceAllMapped(RegExp(r'[A-Z]'), (m) => '_${m[0]!.toLowerCase()}')}',
          ),
        );
        expect(
          logs.join(),
          contains('event=chat.hermes_prompt_answer.${row.$3}'),
        );
      },
    );
  }
}
