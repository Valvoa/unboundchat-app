// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../support/add_code_actions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const awakeChannel = MethodChannel('com.marko.unboundchat/screen_awake');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  setUp(
    () => messenger.setMockMethodCallHandler(awakeChannel, (_) async => null),
  );
  tearDown(() => messenger.setMockMethodCallHandler(awakeChannel, null));

  for (final owner in [true, false]) {
    for (final phase in [
      AddCodePhase.added,
      AddCodePhase.addedBeforeCancel,
      AddCodePhase.cancelled,
      AddCodePhase.rejected,
      if (!owner) AddCodePhase.invalidInput,
      if (!owner) AddCodePhase.unavailable,
    ]) {
      testWidgets('$owner reopens $phase with creating in the first frame', (
        tester,
      ) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final actions = _ReopenActions(owner)
          ..view = AddCodeView(
            phase,
            code: 'old-code',
            sas: 'old-comparison',
            terminal: true,
          );
        final controller = AddCodeController((ref) => actions);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              addCodeControllerProvider.overrideWith2((binding) => controller),
            ],
            child: MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              locale: const Locale('en'),
              home: Builder(
                builder: (context) => TextButton(
                  onPressed: () => Navigator.of(context).push<void>(
                    PageRouteBuilder<void>(
                      transitionDuration: Duration.zero,
                      reverseTransitionDuration: Duration.zero,
                      pageBuilder: (_, _, _) =>
                          AddCodePage(binding: owner ? 'gw-owner' : null),
                    ),
                  ),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        final l = AppLocalizations.of(
          tester.element(find.byType(AddCodePage)),
        )!;
        if (phase == AddCodePhase.addedBeforeCancel) {
          expect(controller.view.phase, AddCodePhase.addedBeforeCancel);
          expect(find.text(l.addCodeRemoveDevice), findsOneWidget);
          expect(actions.newCodes, 0);
          expect(actions.starts, 1);
          return;
        }
        expect(find.text('Device added'), findsNothing);
        expect(find.text('Done'), findsNothing);
        expect(find.text(l.addCodeCreating), findsOneWidget);
        expect(controller.view.phase, AddCodePhase.creating);
        expect(controller.view.outcome, AddCodeOutcome.pending);
        expect(actions.newCodes, 1);
        expect(actions.starts, 0);
        final decisions = logs.where(
          (line) => line.contains('event=api.add_code_reopen.observed'),
        );
        expect(decisions, hasLength(1));
        expect(decisions.single, contains('phase=${LogValue.name(phase)}'));
        expect(logs.join(), isNot(contains('old-code')));
        expect(logs.join(), isNot(contains('old-comparison')));

        actions.release.complete();
        await tester.pumpAndSettle();
        expect(
          controller.view.phase,
          owner ? AddCodePhase.showingCode : AddCodePhase.entering,
        );
        if (owner) {
          expect(find.bySemanticsLabel('K7F2-9QXD-M4PA-7RHT'), findsOneWidget);
        } else {
          expect(find.byType(TextFormField), findsOneWidget);
        }
        expect(find.byType(AddCodePage), findsOneWidget);
      });
    }
  }
}

class _ReopenActions extends TestAddCodeActions {
  _ReopenActions(this.owner);
  final bool owner;
  final release = Completer<void>();
  int newCodes = 0;

  @override
  Future<void> newCode() async {
    newCodes++;
    // Retirement/storage may take arbitrarily long while retaining the old view.
    await release.future;
    view = owner
        ? const AddCodeView(
            AddCodePhase.showingCode,
            code: 'K7F2-9QXD-M4PA-7RHT',
            remaining: Duration(minutes: 10),
          )
        : const AddCodeView(AddCodePhase.entering);
    onChanged();
  }
}
