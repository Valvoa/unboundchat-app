// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/features/e2e/data/add_code_availability_provider.dart';
import 'package:unboundchat/features/e2e/data/add_code_provider.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_page.dart';
import 'package:unboundchat/features/e2e/presentation/add_code_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';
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

  Future<AddCodeController> openPage(
    WidgetTester tester,
    TestAddCodeActions actions, {
    required bool owner,
  }) async {
    final controller = AddCodeController((ref) => actions);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [addCodeControllerProvider.overrideWith2((_) => controller)],
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: const Locale('en'),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) =>
                        AddCodePage(binding: owner ? 'gw-owner' : null),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    return controller;
  }

  testWidgets('verified used-code refusal keeps failure layout and retry', (
    tester,
  ) async {
    final actions = _CancelActions(owner: false);
    final controller = await openPage(tester, actions, owner: false);
    actions.view = const AddCodeView(
      AddCodePhase.unavailable,
      automatic: true,
      terminal: true,
      outcome: AddCodeOutcome.refused,
      endReason: AddCodeEndReason.codeAlreadyUsed,
    );
    actions.onChanged();
    await tester.pumpAndSettle();
    expect(controller.view.isTerminal, isTrue);
    expect(find.byType(AddCodePage), findsOneWidget);
    expect(
      find.text(
        'This code was already used. Make a new one on your other device.',
      ),
      findsOneWidget,
    );
    expect(
      tester.widget<AddCodeScreen>(find.byType(AddCodeScreen)).screen,
      AddCodeFrame.b4,
    );
    expect(find.byType(PixelHopIndicator), findsNothing);
    await tester.tap(find.text('Enter a new code'));
    await tester.pumpAndSettle();
    expect(actions.newCodes, 1);
  });

  testWidgets('too-long device history explains itself in the failure frame', (
    tester,
  ) async {
    final actions = _CancelActions(owner: false);
    await openPage(tester, actions, owner: false);
    actions.view = const AddCodeView(
      AddCodePhase.unavailable,
      terminal: true,
      endReason: AddCodeEndReason.historyTooLong,
    );
    actions.onChanged();
    await tester.pumpAndSettle();
    final l = AppLocalizations.of(tester.element(find.byType(AddCodeScreen)))!;
    expect(find.text(l.addCodeHistoryTooLong), findsOneWidget);
    expect(find.text(l.addCodeFailed), findsNothing);
    expect(
      tester.widget<AddCodeScreen>(find.byType(AddCodeScreen)).screen,
      AddCodeFrame.b4,
    );
    expect(find.byType(PixelHopIndicator), findsNothing);
  });

  testWidgets('pushed route success frame has Material text decoration', (
    tester,
  ) async {
    final actions = TestAddCodeActions();
    await openPage(tester, actions, owner: false);
    actions.view = const AddCodeView(AddCodePhase.added, terminal: true);
    actions.onChanged();
    await tester.pump();
    final l = AppLocalizations.of(tester.element(find.byType(AddCodeScreen)))!;
    for (final label in [l.addCodeAdded, l.addCodeAddedHelp]) {
      final rich = tester.widget<RichText>(
        find.descendant(of: find.text(label), matching: find.byType(RichText)),
      );
      expect(rich.text.style?.decoration, isNot(TextDecoration.underline));
      expect(
        rich.text.style?.decorationStyle,
        isNot(TextDecorationStyle.double),
      );
    }
    await tester.pump(const Duration(milliseconds: 1));
    for (final rich in tester.widgetList<RichText>(
      find.descendant(
        of: find.byType(AddCodeScreen),
        matching: find.byType(RichText),
      ),
    )) {
      expect(
        rich.text.style?.decorationStyle,
        isNot(TextDecorationStyle.double),
      );
    }
    await tester.pumpAndSettle();
  });

  testWidgets('B own back cancellation closes after durable refusal', (
    tester,
  ) async {
    final events = <Map<String, dynamic>>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      if (data?['state'] == 'local_cancel_state') events.add(data!);
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    final actions = _CancelActions(owner: false);
    final controller = await openPage(tester, actions, owner: false);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsNothing);
    expect(controller.localCancelRequested, isTrue);
    expect(controller.view.phase, AddCodePhase.rejected);
    expect(events.map((data) => data['enabled']), ['false', 'true']);
  });

  for (final owner in [true, false]) {
    for (final (cause, phase) in [
      ('peer cancel', AddCodePhase.cancelled),
      ('peer abort', AddCodePhase.unavailable),
      ('lost peer consent', AddCodePhase.unavailable),
      (
        'offer expiry',
        owner ? AddCodePhase.cancelled : AddCodePhase.unavailable,
      ),
      ('peer refusal', AddCodePhase.rejected),
    ]) {
      testWidgets('$owner $cause keeps final frame and retry action', (
        tester,
      ) async {
        final actions = _CancelActions(owner: owner);
        final controller = await openPage(tester, actions, owner: owner);
        final ownerExpired = owner && cause == 'offer expiry';
        actions.view = AddCodeView(
          phase,
          terminal: true,
          endReason: ownerExpired
              ? AddCodeEndReason.ownerExpired
              : AddCodeEndReason.peerEnded,
        );
        actions.onChanged();
        await tester.pumpAndSettle();
        expect(find.byType(AddCodePage), findsOneWidget);
        expect(controller.localCancelRequested, isFalse);
        expect(find.byType(PixelHopIndicator), findsNothing);
        final rejected = !owner && phase == AddCodePhase.rejected;
        expect(
          tester.widget<AddCodeScreen>(find.byType(AddCodeScreen)).screen,
          owner
              ? ownerExpired
                    ? AddCodeFrame.aExpired
                    : AddCodeFrame.aPeerCancelled
              : rejected
              ? AddCodeFrame.bRejected
              : AddCodeFrame.b4,
        );
        final l = AppLocalizations.of(
          tester.element(find.byType(AddCodePage)),
        )!;
        if (owner) {
          expect(
            find.text(
              ownerExpired
                  ? 'This code expired. Make a new one.'
                  : 'Your other device cancelled. It was not added.',
            ),
            findsOneWidget,
          );
          expect(find.text(l.addCodeFailed), findsNothing);
          expect(find.text(l.addCodeNewCode), findsNothing);
        } else if (!rejected) {
          expect(find.text(l.addCodeFailed), findsOneWidget);
          expect(find.text(l.addCodeNewCode), findsOneWidget);
        }
        await tester.tap(
          find.text(
            owner
                ? 'Make a new code'
                : rejected
                ? l.runtimeTasksViewDone
                : l.addCodeNewCode,
          ),
        );
        await tester.pumpAndSettle();
        expect(actions.newCodes, 1);
        expect(find.byType(AddCodePage), findsOneWidget);
        expect(
          controller.view.phase,
          owner ? AddCodePhase.showingCode : AddCodePhase.entering,
        );
        if (owner) {
          expect(controller.view.code, 'H4AB-CDEF-GHJK-LMNP');
          expect(find.bySemanticsLabel('H4AB-CDEF-GHJK-LMNP'), findsOneWidget);
        }
        if (!owner) expect(find.byType(TextFormField), findsOneWidget);
      });
    }
  }

  testWidgets(
    'B wrong code preserves the existing failure text and entry action',
    (tester) async {
      final actions = _WrongCodeActions();
      await openPage(tester, actions, owner: false);
      await tester.enterText(find.byType(TextFormField), 'K7F2-9QXD-M4PA-7RHT');
      await tester.pump();
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(actions.submitted, 'K7F2-9QXD-M4PA-7RHT');
      expect(
        find.text(
          "This code didn't work. It may have expired. "
          'Make a new one on your other device.',
        ),
        findsOneWidget,
      );
      expect(find.text('Make a new code'), findsNothing);
      await tester.tap(find.text('Enter a new code'));
      await tester.pumpAndSettle();
      expect(actions.newCodes, 1);
      expect(find.byType(TextFormField), findsOneWidget);
      expect(
        tester
            .widget<TextFormField>(find.byType(TextFormField))
            .controller!
            .text,
        isEmpty,
      );
    },
  );

  testWidgets(
    'B final retry returns mobile users to the existing scanner entry',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final actions = _CancelActions(owner: false);
      await openPage(tester, actions, owner: false);
      actions.view = const AddCodeView(
        AddCodePhase.unavailable,
        terminal: true,
      );
      actions.onChanged();
      await tester.pumpAndSettle();
      final l = AppLocalizations.of(tester.element(find.byType(AddCodePage)))!;
      await tester.tap(find.text(l.addCodeNewCode));
      await tester.pumpAndSettle();
      expect(find.text(l.addCodeScan), findsOneWidget);
      expect(find.text(l.addCodeEnterInstead), findsOneWidget);
      expect(find.byType(TextFormField), findsNothing);
    },
  );

  for (final phase in AddCodePhase.values.where(
    (phase) => !{
      AddCodePhase.added,
      AddCodePhase.addedBeforeCancel,
      AddCodePhase.entering,
    }.contains(phase),
  )) {
    testWidgets('terminal B $phase never paints a pending spinner', (
      tester,
    ) async {
      final actions = TestAddCodeActions();
      await openPage(tester, actions, owner: false);
      actions.view = AddCodeView(phase, terminal: true);
      actions.onChanged();
      // Check the first terminal paint as well as the settled frame.
      await tester.pump();
      expect(find.byType(PixelHopIndicator), findsNothing);
      expect(find.byType(AddCodePage), findsOneWidget);
      await tester.pumpAndSettle();
      expect(find.byType(PixelHopIndicator), findsNothing);
    });
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    for (final terminal in [AddCodePhase.added, AddCodePhase.rejected]) {
      testWidgets(
        'screen awake follows page lifetime and $terminal on $platform',
        (tester) async {
          const channel = MethodChannel('com.marko.unboundchat/screen_awake');
          final calls = <bool>[];
          final messenger = tester.binding.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(channel, (call) async {
            expect(call.method, 'setEnabled');
            calls.add(call.arguments as bool);
            return null;
          });
          addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
          final actions = TestAddCodeActions()
            ..view = const AddCodeView(
              AddCodePhase.showingCode,
              code: 'K7F2-9QXD-M4PA-7RHT',
            );
          final controller = AddCodeController((ref) => actions);

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                addCodeControllerProvider.overrideWith2(
                  (binding) => controller,
                ),
              ],
              child: const MaterialApp(
                localizationsDelegates: AppLocalizations.localizationsDelegates,
                supportedLocales: AppLocalizations.supportedLocales,
                home: AddCodePage(binding: 'gw-owner'),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(calls, [true]);
          for (final phase in [AddCodePhase.comparing, AddCodePhase.waiting]) {
            actions.view = AddCodeView(phase, sas: '123456abcdef');
            actions.onChanged();
            await tester.pumpAndSettle();
            expect(calls, [true]);
          }
          actions.view = AddCodeView(terminal);
          actions.onChanged();
          await tester.pumpAndSettle();
          expect(calls, [true, false]);
          actions.view = const AddCodeView(
            AddCodePhase.showingCode,
            code: 'K7F2-9QXD-M4PA-7RHT',
          );
          actions.onChanged();
          await tester.pumpAndSettle();
          expect(calls, [true, false, true]);
          await tester.pumpWidget(const SizedBox());
          await tester.pumpAndSettle();
          expect(calls, [true, false, true, false]);
        },
        variant: TargetPlatformVariant.only(platform),
      );
    }
  }

  testWidgets('A Cancel closes the page and reopening requests a fresh code', (
    tester,
  ) async {
    final actions = _CancelActions();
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
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => const AddCodePage(binding: 'gw-owner'),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Cancel'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsNothing);
    expect(controller.view.phase, AddCodePhase.cancelled);
    expect(controller.view.code, isEmpty);
    actions.newCodeWait = Completer<void>();
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(AddCodePage), findsOneWidget);
    expect(actions.newCodes, 1);
    actions.newCodeWait!.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsOneWidget);
    expect(controller.view.phase, AddCodePhase.showingCode);
    expect(controller.localCancelRequested, isFalse);
    expect(find.text('Pairing did not finish. Try again.'), findsNothing);
    actions.view = const AddCodeView(AddCodePhase.cancelled);
    actions.onChanged();
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsOneWidget);
  });
  testWidgets('A unknown Close leaves reconciliation and consent untouched', (
    tester,
  ) async {
    final actions = TestAddCodeActions()
      ..view = const AddCodeView(AddCodePhase.unknown);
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
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => const AddCodePage(binding: 'gw-owner'),
                  ),
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('Checking the result…'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(AddCodePage), findsNothing);
    expect(actions.closes, 0);
    expect(actions.rejections, 0);
    expect(actions.matches, 0);
  });
  testWidgets(
    'A unpublished failure uses existing retry copy, never added copy',
    (tester) async {
      final actions = TestAddCodeActions()
        ..view = const AddCodeView(AddCodePhase.unavailable);
      final controller = AddCodeController((ref) => actions);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            addCodeControllerProvider.overrideWith2((binding) => controller),
          ],
          child: const MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: AddCodePage(binding: 'gw-owner'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Pairing did not finish. Try again.'), findsOneWidget);
      expect(find.text('Check again'), findsOneWidget);
      expect(find.text('Close'), findsOneWidget);
      expect(
        find.text('Your other device may already be added. We keep checking.'),
        findsNothing,
      );
    },
  );
  for (final available in [false, true]) {
    testWidgets(
      'shared B entry is gated and routes to its retained controller ($available)',
      (tester) async {
        final actions = TestAddCodeActions();
        final controller = AddCodeController((ref) => actions);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              addCodeAvailabilityProvider.overrideWith(
                (ref, binding) async => available,
              ),
              addCodeControllerProvider.overrideWith2((binding) => controller),
            ],
            child: const MaterialApp(
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              locale: Locale('en'),
              home: Scaffold(body: AddCodeEntryRow()),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final row = find.text('Connect an agent you use on another device');
        expect(row, available ? findsOneWidget : findsNothing);
        if (available) {
          await tester.tap(row);
          await tester.pumpAndSettle();
          expect(find.byType(AddCodePage), findsOneWidget);
          expect(actions.starts, 1);
          await tester.enterText(
            find.byType(TextFormField),
            'K7F2-9QXD-M4PA-7RHT',
          );
          await tester.pump();
          await tester.tap(find.text('Continue'));
          await tester.pump();
          expect(actions.submitted, 'K7F2-9QXD-M4PA-7RHT');
        }
      },
    );
  }
}

class _WrongCodeActions extends _CancelActions {
  _WrongCodeActions() : super(owner: false) {
    view = const AddCodeView(AddCodePhase.entering);
  }

  @override
  Future<void> submit(String input) async {
    await super.submit(input);
    view = const AddCodeView(AddCodePhase.unavailable, terminal: true);
    onChanged();
  }
}

class _CancelActions extends TestAddCodeActions {
  _CancelActions({this.owner = true}) {
    view = owner
        ? const AddCodeView(
            AddCodePhase.showingCode,
            code: 'K7F2-9QXD-M4PA-7RHT',
            remaining: Duration(minutes: 10),
          )
        : const AddCodeView(AddCodePhase.comparing, sas: '123456abcdef');
  }
  final bool owner;
  int newCodes = 0;
  Completer<void>? newCodeWait;
  @override
  Future<void> reject({required bool mismatch}) async {
    view = AddCodeView(owner ? AddCodePhase.cancelled : AddCodePhase.rejected);
    onChanged();
  }

  @override
  Future<void> newCode() async {
    newCodes++;
    await newCodeWait?.future;
    view = owner
        ? const AddCodeView(
            AddCodePhase.showingCode,
            code: 'H4AB-CDEF-GHJK-LMNP',
            remaining: Duration(minutes: 10),
          )
        : const AddCodeView(AddCodePhase.entering);
    onChanged();
  }
}
