// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_header.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_native_control.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_repository.dart';

import 'package:unboundchat/features/chat/presentation/native_controls/hermes_native_control_dialog.dart';
import 'package:unboundchat/features/chat/presentation/native_controls/hermes_native_controls_controller.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/hermes_native_controls_fixture.dart';

// SDK stream cancellation returns a root-zone future. Let it settle before
// checking the dialog, then flush the widget test's own clock and frames.
Future<void> _settleControl(WidgetTester tester) async {
  await tester.pump();
  await tester.runAsync(() async {
    await Future<void>.delayed(Duration.zero);
  });
  await tester.pumpAndSettle();
}

void main() {
  for (final confirmed in [true, false]) {
    testWidgets('rename reconciles late confirmation=$confirmed', (
      tester,
    ) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final events =
          StreamController<
            HermesConversationResult<HermesConversationMutation>?
          >();
      final repository = FakeConversations()
        ..outcome = HermesConversationOutcome.pending
        ..mutations = events.stream;
      final controller = HermesNativeControlsController(
        localConversationId: 7,
        address: address,
        repository: repository,
        queueText: (_) async => throw StateError('duplicate_command'),
        watchDelivery: () => const Stream.empty(),
        requestStop: () async => throw StateError('unexpected_stop'),
        isCurrent: () => true,
        within: const Duration(seconds: 10),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: HermesNativeControlDialog(
              controller: controller,
              control: HermesNativeControl.rename,
            ),
          ),
        ),
      );
      final l10n = AppLocalizations.of(
        tester.element(find.byType(HermesNativeControlDialog)),
      )!;
      await tester.enterText(
        find.byKey(const ValueKey('hermes-control-value')),
        'private-canary',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      expect(find.text(l10n.loading), findsOneWidget);
      expect(find.text(l10n.hermesControlUnconfirmed), findsNothing);
      events.add(const HermesConversationResult.unknown());
      await tester.pump();
      expect(find.text(l10n.loading), findsOneWidget);
      expect(find.text(l10n.hermesControlUnconfirmed), findsNothing);
      if (confirmed) {
        events.add(
          const HermesConversationResult.accepted(
            HermesConversationMutation(
              localConversationId: 7,
              clientActionId: 'stable',
              expectedRevision: 1,
            ),
          ),
        );
      } else {
        await tester.pump(const Duration(seconds: 8));
      }
      await _settleControl(tester);
      expect(
        find.text(
          confirmed
              ? l10n.agentControlSubmitted('Hermes')
              : l10n.hermesControlUnconfirmed,
        ),
        findsOneWidget,
      );
      expect(repository.names, ['private-canary']);
      expect(repository.watchedActions, ['stable']);
      expect(events.hasListener, isFalse);
      expect(
        logs.lines.join(),
        contains(
          confirmed
              ? 'state=settled_late'
              : 'event=chat.conversation_rename.timed_out',
        ),
      );
      expect(logs.lines.join(), contains('requestId='));
      expect(logs.lines.join(), contains('clientActionId='));
      expect(logs.lines.join(), contains('elapsedMs='));
      expect(logs.lines.join(), isNot(contains('private-canary')));
      await tester.runAsync(events.close);
    });
  }

  for (final width in [320.0, 1280.0]) {
    for (final dark in [false, true]) {
      for (final rtl in [false, true]) {
        testWidgets('menu width $width dark $dark rtl $rtl at large text', (
          tester,
        ) async {
          debugDefaultTargetPlatformOverride = width < 600
              ? TargetPlatform.android
              : TargetPlatform.linux;
          try {
            tester.platformDispatcher.textScaleFactorTestValue = 2;
            addTearDown(
              tester.platformDispatcher.clearTextScaleFactorTestValue,
            );
            tester.view.physicalSize = Size(width, 900);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.resetPhysicalSize);
            addTearDown(tester.view.resetDevicePixelRatio);
            final selected = <HermesNativeControl>[];
            var searches = 0;
            final semantics = tester.ensureSemantics();
            await tester.pumpWidget(
              createTestApp(
                overrides: const [],
                theme: AppTheme.fromSeed(
                  width < 600
                      ? AccentPresets.all.first.color
                      : AccentPresets.all.last.color,
                  dark ? Brightness.dark : Brightness.light,
                ),
                locale: Locale(rtl ? 'ar' : 'en'),
                child: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      textScaler: const TextScaler.linear(2),
                      disableAnimations: true,
                    ),
                    child: Scaffold(
                      body: Column(
                        children: [
                          HermesChatHeader(
                            title:
                                'A very long conversation title with realistic names',
                            onControlSelected: selected.add,
                            onSearch: () => searches++,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.tap(
              find.byKey(const ValueKey('hermes-actions-button')),
            );
            await tester.pumpAndSettle();
            final l10n = AppLocalizations.of(
              tester.element(find.byType(HermesChatHeader)),
            )!;
            for (final label in [
              l10n.rename,
              l10n.hermesControlBranchHere,
              l10n.hermesControlCheckpoints,
              l10n.hermesControlModel,
              l10n.search,
            ]) {
              expect(find.text(label), findsOneWidget);
              expect(find.bySemanticsLabel(label), findsWidgets);
            }
            expect(tester.takeException(), isNull);
            await tester.tap(find.text(l10n.hermesControlBranchHere));
            await tester.pumpAndSettle();
            expect(selected, [HermesNativeControl.branchHere]);
            expect(searches, 0);
            await tester.tap(
              find.byKey(const ValueKey('hermes-actions-button')),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text(l10n.search));
            await tester.pumpAndSettle();
            expect(searches, 1);
            semantics.dispose();
          } finally {
            debugDefaultTargetPlatformOverride = null;
          }
        });
      }
    }
  }

  for (final deliveryStatus in [
    HermesMessageDeliveryStatus.sent,
    HermesMessageDeliveryStatus.notSent,
    HermesMessageDeliveryStatus.needsReview,
  ]) {
    testWidgets(
      'dialog blocks double taps and shows $deliveryStatus with branch hint',
      (tester) async {
        final sent = <String>[];
        final delivery = StreamController<HermesConversationDelivery>();
        final controller = HermesNativeControlsController(
          localConversationId: 7,
          address: address,
          repository: FakeConversations(),
          queueText: (text) async {
            sent.add(text);
            return const HermesQueuedText(
              localMessageId: 8,
              clientMessageId: 'one',
            );
          },
          watchDelivery: () => delivery.stream,
          requestStop: () async => const HermesLiveStopResult(
            state: HermesLiveStopState.requested,
            clientActionId: 'stop',
          ),
          isCurrent: () => true,
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showHermesNativeControlDialog(
                    context,
                    controller: controller,
                    control: HermesNativeControl.branchHere,
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await _settleControl(tester);
        expect(
          find.text(
            'Keep working in this chat; the original stays saved in Hermes.',
          ),
          findsOneWidget,
        );
        await tester.enterText(
          find.byKey(const ValueKey('hermes-control-value')),
          'New work',
        );
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
        await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
        await tester.pump();
        expect(sent, ['/branch --here New work']);
        delivery.add(
          HermesConversationDelivery(
            availability: HermesConversationAvailability.available,
            messages: {
              8: HermesMessageDelivery(
                localMessageId: 8,
                status: deliveryStatus,
                canRetry: false,
                canCancel: false,
              ),
            },
          ),
        );
        await _settleControl(tester);
        expect(
          find.text(switch (deliveryStatus) {
            HermesMessageDeliveryStatus.sent =>
              'Sent. Hermes will answer in this chat.',
            HermesMessageDeliveryStatus.notSent => 'Not sent.',
            _ => 'Not confirmed. Check this chat before trying again.',
          }),
          findsOneWidget,
          reason: tester
              .widget<Text>(find.byKey(const ValueKey('hermes-control-state')))
              .data,
        );
        await tester.tap(find.text('Close'));
        await _settleControl(tester);
        await tester.runAsync(delivery.close);
      },
    );
  }

  for (final control in [
    HermesNativeControl.rename,
    HermesNativeControl.modelOverride,
  ]) {
    testWidgets(
      '$control validates input and sends through its own seam once',
      (tester) async {
        final sent = <String>[];
        final repository = FakeConversations();
        final controller = HermesNativeControlsController(
          localConversationId: 7,
          address: address,
          repository: repository,
          queueText: (text) async {
            sent.add(text);
            return const HermesQueuedText(
              localMessageId: 8,
              clientMessageId: 'one',
            );
          },
          watchDelivery: () => Stream.value(
            const HermesConversationDelivery(
              availability: HermesConversationAvailability.available,
              messages: {
                8: HermesMessageDelivery(
                  localMessageId: 8,
                  status: HermesMessageDeliveryStatus.sent,
                  canRetry: false,
                  canCancel: false,
                ),
              },
            ),
          ),
          requestStop: () async => const HermesLiveStopResult(
            state: HermesLiveStopState.requested,
            clientActionId: 'stop',
          ),
          isCurrent: () => true,
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showHermesNativeControlDialog(
                    context,
                    controller: controller,
                    control: control,
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await _settleControl(tester);
        if (control == HermesNativeControl.modelOverride) {
          await tester.enterText(
            find.byKey(const ValueKey('hermes-control-value')),
            'org/model',
          );
          await tester.enterText(
            find.byKey(const ValueKey('hermes-control-provider')),
            'provider --global',
          );
          await tester.pump();
          await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
          await _settleControl(tester);
          expect(
            find.text('Enter a valid value without extra commands.'),
            findsOneWidget,
          );
          expect(sent, isEmpty);
          await tester.enterText(
            find.byKey(const ValueKey('hermes-control-provider')),
            'provider',
          );
        } else {
          await tester.enterText(
            find.byKey(const ValueKey('hermes-control-value')),
            "Marko's chat",
          );
        }
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
        await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
        await _settleControl(tester);
        if (control == HermesNativeControl.rename) {
          expect(repository.names, ["Marko's chat"]);
          expect(sent, isEmpty);
        } else {
          expect(repository.names, isEmpty);
          expect(sent, ['/model org/model --provider provider --session']);
        }
        expect(
          find.text('Sent. Hermes will answer in this chat.'),
          findsOneWidget,
        );
      },
    );
  }

  testWidgets(
    'rollback lists first, rejects invalid input, and needs a second confirmation',
    (tester) async {
      final sent = <String>[];
      final controller = HermesNativeControlsController(
        localConversationId: 7,
        address: address,
        repository: FakeConversations(),
        queueText: (text) async {
          sent.add(text);
          return const HermesQueuedText(
            localMessageId: 8,
            clientMessageId: 'one',
          );
        },
        watchDelivery: () => Stream.value(
          const HermesConversationDelivery(
            availability: HermesConversationAvailability.available,
            messages: {
              8: HermesMessageDelivery(
                localMessageId: 8,
                status: HermesMessageDeliveryStatus.sent,
                canRetry: false,
                canCancel: false,
              ),
            },
          ),
        ),
        requestStop: () async => const HermesLiveStopResult(
          state: HermesLiveStopState.requested,
          clientActionId: 'stop',
        ),
        isCurrent: () => true,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => showHermesNativeControlDialog(
                  context,
                  controller: controller,
                  control: HermesNativeControl.rollbackList,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await _settleControl(tester);
      expect(
        tester
            .widget<TextField>(
              find.byKey(const ValueKey('hermes-control-value')),
            )
            .enabled,
        isFalse,
      );
      await tester.tap(
        find.byKey(const ValueKey('hermes-control-list-checkpoints')),
      );
      await _settleControl(tester);
      expect(sent, ['/rollback']);
      await tester.tap(
        find.byKey(const ValueKey('hermes-control-choose-checkpoint')),
      );
      await _settleControl(tester);
      await tester.enterText(
        find.byKey(const ValueKey('hermes-control-value')),
        '1 --force',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
      await _settleControl(tester);
      expect(
        find.byKey(const ValueKey('hermes-control-confirm-rollback')),
        findsNothing,
      );
      expect(sent, ['/rollback']);
      await tester.enterText(
        find.byKey(const ValueKey('hermes-control-value')),
        'abcd',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
      await _settleControl(tester);
      expect(
        find.text('Restore files to this checkpoint? Chat messages will stay.'),
        findsOneWidget,
      );
      expect(sent, ['/rollback']);
      await tester.tap(find.text('Cancel').last);
      await _settleControl(tester);
      expect(sent, ['/rollback']);
      await tester.tap(find.byKey(const ValueKey('hermes-control-submit')));
      await _settleControl(tester);
      await tester.tap(
        find.byKey(const ValueKey('hermes-control-confirm-rollback')),
      );
      await _settleControl(tester);
      expect(sent, ['/rollback', '/rollback abcd']);
    },
  );

  testWidgets('an open menu cannot act on a replacement owner', (tester) async {
    final oldControls = <HermesNativeControl>[];
    final newControls = <HermesNativeControl>[];
    final callback = ValueNotifier<ValueChanged<HermesNativeControl>>(
      oldControls.add,
    );
    addTearDown(callback.dispose);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: callback,
            builder: (context, onControl, child) =>
                HermesChatHeader(title: 'Chat', onControlSelected: onControl),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hermes-actions-button')));
    await tester.pumpAndSettle();
    callback.value = newControls.add;
    await tester.pump();
    await tester.tap(find.text('Branch here'));
    await tester.pumpAndSettle();
    expect(oldControls, isEmpty);
    expect(newControls, isEmpty);
  });

  testWidgets('menu supports Tab and Enter selection', (tester) async {
    final selected = <HermesNativeControl>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatHeader(
            title: 'Chat',
            onControlSelected: selected.add,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hermes-actions-button')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(selected, [HermesNativeControl.rename]);
  });

  testWidgets('menu supports keyboard Escape without a control submission', (
    tester,
  ) async {
    final selected = <HermesNativeControl>[];
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesChatHeader(
            title: 'Chat',
            onControlSelected: selected.add,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('hermes-actions-button')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(selected, isEmpty);
    expect(find.text('Branch here'), findsNothing);
  });
}
