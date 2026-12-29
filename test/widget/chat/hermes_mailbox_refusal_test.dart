// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_chat_input.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  for (final recovery in [
    'automatic',
    'manual',
    'edited',
    'covered',
    'background',
    'disabled',
    'backoff',
  ]) {
    testWidgets('mailbox refusal retains draft and recovers: $recovery', (
      tester,
    ) async {
      var calls = 0;
      final enabled = ValueNotifier(true);
      addTearDown(enabled.dispose);
      var full = true;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            locale: const Locale('en'),
            home: Scaffold(
              body: ValueListenableBuilder<bool>(
                valueListenable: enabled,
                builder: (_, value, _) => HermesChatInput(
                  enabled: value,
                  onSend: (text) async {
                    calls++;
                    if (full) throw const HermesMailboxCapacityException();
                  },
                ),
              ),
            ),
          ),
        ),
      );
      final field = find.byType(TextField);
      await tester.enterText(field, 'PRIVATE-MAILBOX-DRAFT');
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pumpAndSettle();
      expect(calls, 1);
      expect(
        tester.widget<TextField>(field).controller!.text,
        'PRIVATE-MAILBOX-DRAFT',
      );
      expect(find.text('Not sent'), findsOneWidget);
      expect(
        find.text(
          'The server’s message queue is full. We’ll retry while this chat is open and your draft is unchanged.',
        ),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);
      expect(logs.join(), contains('errorCode=hermes_mailbox_full'));
      expect(logs.join(), isNot(contains('PRIVATE-MAILBOX-DRAFT')));
      if (recovery == 'disabled') {
        enabled.value = false;
        await tester.pumpAndSettle();
        expect(find.text('Not sent'), findsOneWidget);
        await tester.pump(const Duration(seconds: 31));
        expect(calls, 1);
        full = false;
        enabled.value = true;
        await tester.pumpAndSettle();
        await tester.pump(const Duration(seconds: 301));
        await tester.pumpAndSettle();
        expect(calls, 2);
        await tester.pumpWidget(const SizedBox.shrink());
        return;
      }
      if (recovery == 'backoff') {
        await tester.pump(const Duration(seconds: 30));
        await tester.pumpAndSettle();
        expect(calls, 2);
        await tester.pump(const Duration(seconds: 59));
        expect(calls, 2);
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(calls, 3);
        await tester.pump(const Duration(seconds: 119));
        expect(calls, 3);
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(calls, 4);
        await tester.pumpWidget(const SizedBox.shrink());
        return;
      }
      full = false;
      if (recovery == 'manual') {
        await tester.tap(find.text('Retry'));
      } else if (recovery == 'edited') {
        await tester.enterText(field, 'new intent');
      } else if (recovery == 'background') {
        for (final state in [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
      } else if (recovery == 'covered') {
        final context = tester.element(field);
        unawaited(
          showDialog<void>(
            context: context,
            builder: (_) => const AlertDialog(content: Text('Cover')),
          ),
        );
      }
      await tester.pump(const Duration(seconds: 31));
      await tester.pumpAndSettle();
      expect(
        calls,
        ['edited', 'covered', 'background'].contains(recovery) ? 1 : 2,
      );
      if (recovery == 'background') {
        for (final state in [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
      }
      if (recovery == 'automatic' || recovery == 'manual') {
        expect(tester.widget<TextField>(field).controller!.text, isEmpty);
        expect(find.text('Not sent'), findsNothing);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  for (final brightness in Brightness.values) {
    testWidgets('mailbox refusal before and after in ${brightness.name}', (
      tester,
    ) async {
      await loadDesignGoldenFonts();
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      const capture = ValueKey('mailbox-refusal-capture');
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        home: RepaintBoundary(
          key: capture,
          child: Scaffold(
            body: Column(
              children: [
                const Spacer(),
                HermesChatInput(
                  onSend: (_) async =>
                      throw const HermesMailboxCapacityException(),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.enterText(
        find.byType(TextField),
        'Please send this message.',
      );
      await tester.pumpAndSettle();
      await expectLater(
        find.byKey(capture),
        matchesGoldenFile(
          'goldens/hermes_mailbox_before_${brightness.name}.png',
        ),
      );
      await tester.tap(find.byKey(const ValueKey('hermes-send-button')));
      await tester.pumpAndSettle();
      await expectLater(
        find.byKey(capture),
        matchesGoldenFile(
          'goldens/hermes_mailbox_refused_${brightness.name}.png',
        ),
      );
    });
  }
}
