// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_live_state.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/features/agent/presentation/widgets/browser_live/agent_browser_dialog_host.dart';

import '../../helpers/service_failure_logs.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import 'agent_browser_test_fakes.dart';

AgentBrowserDialog dialog(
  String type, {
  String id = 'dialog-1',
  String? message,
}) => AgentBrowserDialog(
  sessionId: 'browser-session-1',
  tabId: 'tab-1',
  pageId: 'page-1',
  id: id,
  type: type,
  message: message ?? '<b>private-page-message</b>',
  defaultValue: 'private-default',
  origin: 'https://example.com:8443',
);

Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pump();
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);
  var scenarioDark = false;
  var scenarioWidth = 412.0;
  var scenarioScale = 1.0;

  Future<(FakeAgentBrowserControls, ValueNotifier<AgentBrowserLiveState?>)>
  pump(
    WidgetTester tester,
    AgentBrowserDialog? pending, {
    bool takeover = true,
    bool? dark,
    double? width,
    double? scale,
  }) async {
    dark ??= scenarioDark;
    width ??= scenarioWidth;
    scale ??= scenarioScale;
    tester.view.physicalSize = Size(width, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = scale;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final live = ValueNotifier<AgentBrowserLiveState?>(
      sampleLiveState(inTakeover: takeover).copyWith(pendingDialog: pending),
    );
    final controls = FakeAgentBrowserControls(initial: live.value);
    await tester.pumpWidget(
      createTestApp(
        theme: dark ? AppTheme.dark : AppTheme.light,
        overrides: controls.overrides,
        child: MediaQuery(
          data: MediaQueryData(
            size: Size(width, 1000),
            textScaler: TextScaler.linear(scale),
            disableAnimations: true,
          ),
          child: Scaffold(
            body: ValueListenableBuilder<AgentBrowserLiveState?>(
              valueListenable: live,
              builder: (_, value, _) => AgentBrowserDialogHost(
                live: value,
                child: const Text('page'),
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
    return (controls, live);
  }

  for (final dark in [false, true]) {
    for (final width in [412.0, 1280.0]) {
      for (final scale in [1.0, 2.0]) {
        for (final type in ['alert', 'confirm', 'prompt', 'beforeunload']) {
          testWidgets('$type dark=$dark width=$width scale=$scale', (
            tester,
          ) async {
            final semantics = tester.ensureSemantics();
            final logs = captureServiceFailureLogs();
            final (controls, _) = await pump(
              tester,
              dialog(type),
              dark: dark,
              width: width,
              scale: scale,
            );
            final title = switch (type) {
              'confirm' => 'This page asks you to confirm',
              'prompt' => 'This page asks for input',
              'beforeunload' => 'Leave this page?',
              _ => 'Message from this page',
            };
            expect(find.text(title), findsWidgets);
            expect(find.byType(SelectableText), findsOneWidget);
            expect(find.text('<b>private-page-message</b>'), findsOneWidget);
            expect(find.text('https://example.com:8443'), findsOneWidget);
            expect(
              find.text(type == 'beforeunload' ? 'Stay' : 'Cancel'),
              type == 'alert' ? findsNothing : findsOneWidget,
            );
            if (type == 'prompt') {
              final field = tester.widget<TextField>(find.byType(TextField));
              expect(field.controller!.text, 'private-default');
              expect(tester.testTextInput.isVisible, isTrue);
              await tester.enterText(find.byType(TextField), 'private-answer');
            } else {
              expect(find.byType(TextField), findsNothing);
            }
            final primary = find.widgetWithText(
              AppDialogButton,
              type == 'beforeunload' ? 'Leave' : 'OK',
            );
            expect(tester.getSize(primary).height, greaterThanOrEqualTo(44));
            if (type != 'alert') {
              final secondary = find.widgetWithText(
                AppDialogButton,
                type == 'beforeunload' ? 'Stay' : 'Cancel',
              );
              expect(
                tester.getSize(secondary).height,
                greaterThanOrEqualTo(44),
              );
              expect(
                tester.getCenter(primary).dx,
                greaterThan(tester.getCenter(secondary).dx),
              );
              expect(
                tester.getCenter(primary).dy,
                tester.getCenter(secondary).dy,
              );
            }

            expect(
              tester
                  .getSemantics(primary)
                  .getSemanticsData()
                  .flagsCollection
                  .isButton,
              isTrue,
            );
            await tester.tap(primary);
            await settle(tester);
            expect(controls.dialogAnswers, hasLength(1));
            expect(controls.dialogAnswers.single.$1.id, 'dialog-1');
            expect(controls.dialogAnswers.single.$2, isTrue);
            expect(
              controls.dialogAnswers.single.$3,
              type == 'prompt' ? 'private-answer' : null,
            );
            expect(
              logs,
              contains(contains('event=agent.browser_native_call.ok')),
            );
            expect(logs.join(), isNot(contains('private-')));
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox());
            await settle(tester);
            semantics.dispose();
          });
        }
      }
    }
  }

  for (final dark in [false, true]) {
    for (final width in [412.0, 1280.0]) {
      for (final scale in [1.0, 2.0]) {
        group('states dark=$dark width=$width scale=$scale', () {
          setUp(() {
            scenarioDark = dark;
            scenarioWidth = width;
            scenarioScale = scale;
          });

          for (final type in ['alert', 'confirm', 'prompt', 'beforeunload']) {
            for (final dismissal in [
              'escape',
              'back',
              'outside',
              if (type != 'alert') 'cancel',
            ]) {
              testWidgets(
                '$dismissal answers $type with native dismissal semantics',
                (tester) async {
                  final (controls, _) = await pump(tester, dialog(type));
                  switch (dismissal) {
                    case 'escape':
                      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
                    case 'back':
                      await tester.binding.handlePopRoute();
                    case 'outside':
                      await tester.tapAt(const Offset(2, 2));
                    case 'cancel':
                      await tester.tap(
                        find.text(type == 'beforeunload' ? 'Stay' : 'Cancel'),
                      );
                  }
                  await settle(tester);
                  expect(controls.dialogAnswers, hasLength(1));
                  expect(controls.dialogAnswers.single.$2, type == 'alert');
                  expect(find.byType(AppDialog), findsNothing);
                },
              );
            }
          }

          testWidgets('agent control never opens a page dialog', (
            tester,
          ) async {
            final (controls, _) = await pump(
              tester,
              dialog('confirm'),
              takeover: false,
            );
            expect(find.byType(AppDialog), findsNothing);
            expect(controls.dialogAnswers, isEmpty);
          });

          testWidgets(
            'replacement closes stale modal before opening the next; no stale answer',
            (tester) async {
              final logs = captureServiceFailureLogs();
              final (controls, live) = await pump(tester, dialog('prompt'));
              live.value = live.value!.copyWith(
                pendingDialog: dialog(
                  'confirm',
                  id: 'dialog-2',
                  message: 'replacement',
                ),
              );
              await settle(tester);
              await settle(tester);
              expect(controls.dialogAnswers, isEmpty);
              expect(find.byType(AppDialog), findsOneWidget);
              expect(find.text('replacement'), findsOneWidget);
              expect(
                find.text('The page changed before you answered.'),
                findsOneWidget,
              );
              expect(
                logs,
                contains(contains('event=agent.browser_native_call.cancelled')),
              );
              await tester.tap(find.text('OK'));
              await settle(tester);
              expect(controls.dialogAnswers.single.$1.id, 'dialog-2');
            },
          );

          for (final change in ['gone', 'handback', 'session']) {
            testWidgets('$change retires the modal without answering', (
              tester,
            ) async {
              final (controls, live) = await pump(tester, dialog('confirm'));
              live.value = switch (change) {
                'gone' => live.value!.copyWith(clearPendingDialog: true),
                'handback' => live.value!.copyWith(inTakeover: false),
                _ => null,
              };
              await settle(tester);
              expect(find.byType(AppDialog), findsNothing);
              expect(controls.dialogAnswers, isEmpty);
            });
          }

          testWidgets(
            'handback and retake can present the same still-pending dialog',
            (tester) async {
              final (controls, live) = await pump(tester, dialog('confirm'));
              live.value = live.value!.copyWith(inTakeover: false);
              await tester.pump();
              live.value = live.value!.copyWith(inTakeover: true);
              await settle(tester);
              await settle(tester);
              expect(controls.dialogAnswers, isEmpty);
              expect(find.byType(AppDialog), findsOneWidget);
              await tester.tap(find.text('Cancel'));
              await settle(tester);
              expect(controls.dialogAnswers.single.$2, false);
            },
          );

          testWidgets(
            'native stale refusal gives changed-page notice and diagnostic',
            (tester) async {
              final logs = captureServiceFailureLogs();
              final (controls, _) = await pump(tester, dialog('confirm'));
              controls.onAnswerDialog = (_, _, _) async => false;
              await tester.tap(find.text('OK'));
              await settle(tester);
              expect(
                find.text('The page changed before you answered.'),
                findsOneWidget,
              );
              expect(
                logs,
                contains(contains('event=agent.browser_native_call.cancelled')),
              );
            },
          );

          testWidgets(
            'answer failure gives feedback and content-free diagnostics',
            (tester) async {
              final logs = captureServiceFailureLogs();
              final (controls, _) = await pump(tester, dialog('prompt'));
              controls.onAnswerDialog = (_, _, _) async =>
                  throw StateError('private-answer');
              await tester.tap(find.text('OK'));
              await settle(tester);
              expect(
                logs,
                contains(
                  allOf(
                    contains('event=agent.browser_native_call.failed'),
                    contains('errorCode='),
                    contains('errorRuntimeType='),
                  ),
                ),
              );
              expect(logs.join(), isNot(contains('private-answer')));
              expect(
                find.text("That didn't work in the browser. Try again."),
                findsWidgets,
              );
            },
          );

          testWidgets(
            'unknown answer timeout never replays and queues replacement until resolved',
            (tester) async {
              final logs = captureServiceFailureLogs();
              final (controls, live) = await pump(tester, dialog('prompt'));
              final gate = Completer<bool>();
              controls.onAnswerDialog = (_, _, _) => gate.future;
              await tester.tap(find.text('OK'));
              await settle(tester);
              live.value = live.value!.copyWith(
                pendingDialog: dialog('confirm', id: 'next'),
              );
              await tester.pump();
              expect(find.byType(AppDialog), findsNothing);
              await tester.pump(
                InteractionBudgets.longOperation + const Duration(seconds: 1),
              );
              await settle(tester);
              expect(
                logs,
                contains(contains('event=agent.browser_native_call.timed_out')),
              );
              expect(controls.dialogAnswers, hasLength(1));
              expect(find.byType(AppDialog), findsOneWidget);
              gate.complete(true);
              await settle(tester);
              expect(controls.dialogAnswers, hasLength(1));
            },
          );

          testWidgets('long plain message scrolls after twelve scaled lines', (
            tester,
          ) async {
            await pump(
              tester,
              dialog(
                'alert',
                message: List.filled(40, 'plain <b>line</b>').join('\n'),
              ),
              width: 412,
              scale: 2,
            );
            expect(tester.takeException(), isNull);
            final scroll = find
                .ancestor(
                  of: find.byType(SelectableText),
                  matching: find.byType(SingleChildScrollView),
                )
                .first;
            await tester.drag(scroll, const Offset(0, -300));
            await tester.pump();
            expect(tester.takeException(), isNull);
          });
        });
      }
    }
  }
}
