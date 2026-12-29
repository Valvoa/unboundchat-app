// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_input.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';
import '../../helpers/test_provider_overrides.dart';

void _testWidgets(
  String description,
  Future<void> Function(WidgetTester) body,
) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 30));
    }
  });
}

void main() {
  setUp(
    () => initTestPreferences(values: {'helper_transcription_enabled': false}),
  );

  for (final hermes in [false, true]) {
    final name = hermes ? 'Hermes' : 'native and agent';
    final field = find.byKey(
      ValueKey(hermes ? 'hermes-text-field' : ScenarioKeys.chatInput),
    );
    final send = find.byKey(
      ValueKey(hermes ? 'hermes-send-button' : ScenarioKeys.chatSendButton),
    );
    final l10n = AppLocalizationsEn();

    Future<void> mount(
      WidgetTester tester,
      Future<bool> Function(void Function(int)? onAccepted) action,
    ) async {
      final fixture = createTestOverrides(models: [testModelClaude35]);
      addTearDown(fixture.db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [...fixture.overrides, ...streamOverrides()],
          child: Scaffold(
            body: hermes
                ? HermesChatInput(
                    onSend: (_) async {
                      await action(null);
                    },
                  )
                : ChatInput(onSend: (_, _, {onAccepted}) => action(onAccepted)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(field, 'Keep my draft');
      await tester.pump();
    }

    if (!hermes) {
      _testWidgets(
        'saved callback releases composer before follow-up finishes',
        (tester) async {
          final followUp = Completer<bool>();
          late void Function(int) accept;
          await mount(tester, (onAccepted) {
            accept = onAccepted!;
            return followUp.future;
          });
          await tester.tap(send);
          await tester.pump();
          accept(42);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(tester.widget<TextField>(field).controller!.text, isEmpty);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          followUp.completeError(StateError('Synthetic follow-up error'));
          await tester.pumpAndSettle();
          expect(find.text(l10n.failedToSend), findsNothing);
          expect(tester.takeException(), isNull);
        },
      );
    }

    _testWidgets(
      '$name: slow saved acknowledgement stays pending, sends once',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final saved = Completer<bool>();
        var sends = 0;
        await mount(tester, (_) {
          sends++;
          return saved.future;
        });
        await tester.tap(send);
        await tester.pump();
        await tester.tap(send, warnIfMissed: false);
        await tester.pump();
        expect(sends, 1);
        await tester.pump(const Duration(seconds: 9));
        expect(find.text(l10n.failedToSend), findsNothing);
        expect(find.text(l10n.hermesProblemTimedOut), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(
          tester.widget<TextField>(field).controller!.text,
          'Keep my draft',
        );
        await tester.tap(send, warnIfMissed: false);
        await tester.pump();
        expect(sends, 1);
        saved.complete(true);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        expect(find.text(l10n.failedToSend), findsNothing);
        expect(sends, 1);
        expect(logs.join(), contains('event=ui.guarded_action.timed_out'));
        expect(logs.join(), contains('reason=deadline_exceeded'));
        expect(logs.join(), contains('errorCode=operation_timed_out'));
        expect(logs.join(), isNot(contains('event=chat.send_message.failed')));
      },
    );

    for (final slow in [false, true]) {
      _testWidgets(
        '$name: real rejection keeps draft and shows error once: slow=$slow',
        (tester) async {
          final saved = Completer<bool>();
          await mount(tester, (_) => saved.future);
          await tester.tap(send);
          await tester.pump();
          if (slow) await tester.pump(const Duration(seconds: 9));
          saved.completeError(
            const HermesMessengerException(
              HermesMessengerFailure.replyTargetUnavailable,
            ),
          );
          await tester.pumpAndSettle();
          expect(
            tester.widget<TextField>(field).controller!.text,
            'Keep my draft',
          );
          expect(
            find.text(
              hermes
                  ? l10n.hermesReplyTargetUnavailableFailure
                  : l10n.failedToSend,
            ),
            findsOneWidget,
          );
          expect(find.byType(CircularProgressIndicator), findsNothing);
        },
      );
    }

    for (final fail in [false, true]) {
      _testWidgets(
        '$name: leaving during send has no late banner: fail=$fail',
        (tester) async {
          final saved = Completer<bool>();
          await mount(tester, (_) => saved.future);
          await tester.tap(send);
          await tester.pump();
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 9));
          if (fail) {
            saved.completeError(StateError('Synthetic rejection'));
          } else {
            saved.complete(true);
          }
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.text(l10n.failedToSend), findsNothing);
        },
      );
    }
  }
}
