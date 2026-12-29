// SPDX-License-Identifier: MIT
import '../../support/e2e_controller_fixture.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_pairing_provider.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import 'package:unboundchat/features/e2e/data/manual_pairing_provider.dart';
import 'package:unboundchat/features/e2e/presentation/paired_history_offer.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_page.dart';
import 'package:unboundchat/features/e2e/presentation/pairing_screen.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_history_import_screen.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/hermes_history_offer.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/history_import_fake.dart';
import '../../helpers/importui_fixture.dart';
import '../../helpers/test_app.dart';

class OfferPairingActions implements PairingActions {
  @override
  Future<void> cancel() async {}
  @override
  Future<void> confirm() async {}
  @override
  Future<PairingComparison> start(String text, String? binding) async =>
      PairingComparison(
        sas: 'fixture',
        fingerprint: 'fixture',
        expires: DateTime(2099),
        binding: binding,
      );
}

Future<E2eControllerFixture<PairingController, PairingState>> pairedController(
  FakeHistory history,
) async {
  final fixture = E2eControllerFixture<PairingController, PairingState>(
    () => PairingController((ref) => OfferPairingActions()),
    provider: e2ePairingControllerProvider(null),
    overrides: [hermesHistoryImportPortProvider.overrideWithValue(history)],
  );
  await fixture.notifier.start('fixture', null);
  await fixture.notifier.confirm();
  return fixture;
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    AppLogger.instance.clearSessionSink();
    expect(logs.join(), isNot(contains('private-')));
  });
  for (final path in ['manual', 'qr']) {
    testWidgets('$path pairing routes discovery to its paired binding', (
      tester,
    ) async {
      final fake = FakeHistory();
      final manual = ManualPairingController(
        ownerForOperation: (_) => throw StateError('Unexpected reservation'),
        mailbox: (_, _, _, _) async => throw StateError('Unexpected request'),
        onPaired: (_) async {},
        mailboxUrl: 'wss://mailbox.example/e2e/v1',
      );
      final qrFixture = E2eControllerFixture<PairingController, PairingState>(
        () => PairingController((ref) => OfferPairingActions()),
        overrides: [
          manualPairingControllerProvider(null).overrideWithValue(manual),
          agentProfilesProvider.overrideWith(
            (ref) =>
                Stream.value({'paired-$path': AgentProfile.hermesDefaults}),
          ),
          hermesHistoryImportPortProvider.overrideWithValue(fake),
        ],
        provider: e2ePairingControllerProvider(null),
      );
      final qr = qrFixture.notifier;
      if (path == 'manual') {
        manual.state = const ManualPairingPaired('paired-manual');
      } else {
        await qr.start('fixture', 'paired-qr');
        await qr.confirm();
      }
      addTearDown(manual.dispose);

      await tester.pumpWidget(
        qrFixture.scope(
          createTestApp(child: const E2ePairingPage(), overrides: const []),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<PairedHistoryOffer>(find.byType(PairedHistoryOffer))
            .gatewayId,
        'paired-$path',
      );
      expect(find.text('Choose conversations'), findsOneWidget);
      expect(fake.calls, ['local', 'list:']);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }
  testWidgets('offer opens the same loaded list without another discovery', (
    tester,
  ) async {
    final fake = FakeHistory()..next = 'next';
    final cFixture = await pairedController(fake);

    await tester.pumpWidget(
      cFixture.scope(
        createTestApp(
          child: PairingScreen(
            controllerProvider: cFixture.provider,
            historyOffer: const HermesHistoryOffer(gatewayId: 'fixture'),
          ),
          overrides: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('3 earlier conversations'), findsOneWidget);
    expect(logs.join(), contains('outcome=shown'));
    expect(logs.join(), contains('platforms=1'));
    await tester.tap(find.byKey(const ValueKey('hermes-history-offer-choose')));
    await tester.pumpAndSettle();
    expect(find.byType(HermesHistoryImportScreen), findsOneWidget);
    expect(fake.calls, ['local', 'list:', 'list:next']);
    expect(logs.join(), contains('outcome=choose_tapped'));
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final reason in ['none_selectable', 'list_failed', 'list_timeout']) {
    testWidgets('offer collapses and logs $reason', (tester) async {
      final fake = FakeHistory()
        ..catalog = [[]]
        ..listFails = reason == 'list_failed'
        ..listTimeout = reason == 'list_timeout';
      await tester.pumpWidget(
        createTestApp(
          child: const HermesHistoryOffer(gatewayId: 'fixture'),
          overrides: [hermesHistoryImportPortProvider.overrideWithValue(fake)],
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('hermes-history-offer-choose')),
        findsNothing,
      );
      expect(logs.join(), contains('outcome=not_shown'));
      expect(logs.join(), contains('reason=$reason'));
      if (reason != 'none_selectable') {
        expect(logs.join(), contains('errorRuntimeType='));
        expect(logs.join(), contains('errorCode='));
      }
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('checking lasts until all metadata pages settle', (tester) async {
    final fake = FakeHistory()
      ..next = 'next'
      ..listGate = Completer<void>();
    await tester.pumpWidget(
      createTestApp(
        child: const HermesHistoryOffer(gatewayId: 'fixture'),
        overrides: [hermesHistoryImportPortProvider.overrideWithValue(fake)],
      ),
    );
    await tester.pump(const Duration(milliseconds: 1));
    expect(find.text('Looking for past conversations…'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-history-offer-choose')),
      findsNothing,
    );
    fake.listGate!.complete();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('hermes-history-offer-choose')),
      findsOneWidget,
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('verified no-capability skips discovery and logs the omission', (
    tester,
  ) async {
    final fake = FakeHistory();
    const profile = AgentProfile(
      engine: AgentEngineKind.openclaw,
      state: AgentProfileState.ready,
      capabilities: AgentCapabilities.openclaw,
    );
    await tester.pumpWidget(
      createTestApp(
        child: const PairedHistoryOffer(gatewayId: 'fixture'),
        overrides: [
          agentProfilesProvider.overrideWith(
            (ref) => Stream.value({'fixture': profile}),
          ),
          hermesHistoryImportPortProvider.overrideWithValue(fake),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(fake.calls, isEmpty);
    expect(logs.join(), contains('reason=no_capability'));
  });
  testWidgets(
    'profile read error collapses and logs without starting discovery',
    (tester) async {
      final fake = FakeHistory();
      await tester.pumpWidget(
        createTestApp(
          child: const PairedHistoryOffer(gatewayId: 'fixture'),
          overrides: [
            agentProfilesProvider.overrideWith(
              (ref) => Stream.error(StateError('private-profile')),
            ),
            hermesHistoryImportPortProvider.overrideWithValue(fake),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(fake.calls, isEmpty);
      expect(logs.join(), contains('reason=list_failed'));
      expect(logs.join(), contains('errorRuntimeType='));
      expect(logs.join(), contains('errorCode=async_read_failed'));
    },
  );
  testWidgets('profile failures log after capability changes', (tester) async {
    final profiles = StreamController<Map<String, AgentProfile>>();
    addTearDown(profiles.close);
    await tester.pumpWidget(
      createTestApp(
        child: const PairedHistoryOffer(gatewayId: 'fixture'),
        overrides: [
          agentProfilesProvider.overrideWith((ref) => profiles.stream),
          hermesHistoryImportPortProvider.overrideWithValue(FakeHistory()),
        ],
      ),
    );
    profiles.add({});
    await tester.pumpAndSettle();
    expect(logs.join(), contains('reason=no_capability'));
    profiles.add({'fixture': AgentProfile.hermesDefaults});
    await tester.pumpAndSettle();
    expect(find.text('Choose conversations'), findsOneWidget);
    profiles.addError(StateError('private-profile'));
    await tester.pumpAndSettle();
    expect(find.text('Choose conversations'), findsNothing);
    expect(logs.join(), contains('reason=list_failed'));
    expect(logs.join(), contains('errorCode=async_read_failed'));
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
    'filter counts stay stable; visible bulk selection preserves hidden ticks',
    (tester) async {
      final c = ImportuiFixtureController(importuiState('select', 'en'));
      await pumpDesignGolden(
        tester,
        home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        tickerModeEnabled: true,
        overrides: [
          hermesHistoryImportControllerProvider(
            'fixture',
          ).overrideWith(() => c),
        ],
      );
      expect(find.text('All · 41'), findsOneWidget);
      expect(find.text('Telegram · 33'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('hermes-import-filter-cli')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(c.state.selected, hasLength(9));
      expect(
        find.byKey(const ValueKey('hermes-import-row-specimen-0')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-import-select-all')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(c.state.selected, hasLength(14));
      expect(find.text('Import 14 conversations'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('hermes-import-select-all')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(c.state.selected, hasLength(8));
      await tester.tap(find.byKey(const ValueKey('hermes-import-filter-all')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(find.text('All · 41'), findsOneWidget);
      expect(find.text('Import 8 conversations'), findsOneWidget);
    },
  );
  testWidgets(
    'chips remain enabled while paused and imported rows announce status',
    (tester) async {
      final c = ImportuiFixtureController(importuiState('paused', 'en'));
      final semantics = tester.ensureSemantics();
      await pumpDesignGolden(
        tester,
        home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        tickerModeEnabled: true,
        overrides: [
          hermesHistoryImportControllerProvider(
            'fixture',
          ).overrideWith(() => c),
        ],
      );
      await tester.tap(find.byKey(const ValueKey('hermes-import-filter-cli')));
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        tester
            .widget<PillChip>(
              find.byKey(const ValueKey('hermes-import-filter-cli')),
            )
            .on,
        isTrue,
      );
      final row = find.byKey(const ValueKey('hermes-import-row-specimen-3'));
      expect(row, findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('nginx.*Imported')), findsOneWidget);
      expect(find.text('Resume import'), findsOneWidget);
      semantics.dispose();
    },
  );
  testWidgets(
    'keyboard reaches chips then bulk selection then a row; Space toggles once',
    (tester) async {
      final c = ImportuiFixtureController(importuiState('select', 'en'));
      await pumpDesignGolden(
        tester,
        home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        tickerModeEnabled: true,
        overrides: [
          hermesHistoryImportControllerProvider(
            'fixture',
          ).overrideWith(() => c),
        ],
      );
      for (var i = 0; i < 6; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      }
      final before = c.state.selected.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump(const Duration(milliseconds: 1));
      expect(c.state.selected.length, before - 1);
    },
  );
  testWidgets('all-imported state hides bulk select and pinned action', (
    tester,
  ) async {
    final c = ImportuiFixtureController(importuiState('all_done', 'en'));
    await pumpDesignGolden(
      tester,
      home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        hermesHistoryImportControllerProvider('fixture').overrideWith(() => c),
      ],
    );
    expect(find.text('Everything is imported'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('hermes-import-select-all')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('hermes-import-action')), findsNothing);
  });
}
