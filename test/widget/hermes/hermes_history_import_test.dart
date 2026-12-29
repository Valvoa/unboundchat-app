// SPDX-License-Identifier: MIT
import 'dart:ui' show CheckedState;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/e2e/data/history_import_provider.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_controller.dart';
import 'package:unboundchat/features/hermes/hermes_history_import_models.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_history_import_screen.dart';
import 'package:unboundchat/features/hermes/presentation/screens/hermes_history_import_view.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/history_import_fake.dart';
import '../../helpers/test_app.dart';

// Representative stock metadata, not a claim about a live gateway.
List<HermesPastConversation> conversations({
  bool running = false,
  bool done = false,
  bool paused = false,
}) => [
  for (var i = 0; i < 24; i++)
    HermesPastConversation(
      session: 'fixture-$i',
      title: i == 0
          ? 'Planning a long journey with a deliberately long conversation title'
          : i == 1
          ? null
          : 'Project discussion ${i + 1}',
      platform: ['telegram', 'cli', 'discord', 'api_server'][i % 4],
      startedAt: DateTime.utc(2025, 5, 10 + i % 20),
      messageCount: 12 + i,
      status: done
          ? i == 23
                ? HermesPastConversationStatus.failed
                : HermesPastConversationStatus.imported
          : paused && i < 3
          ? HermesPastConversationStatus.imported
          : paused
          ? HermesPastConversationStatus.queued
          : running && i == 0
          ? HermesPastConversationStatus.importing
          : running
          ? HermesPastConversationStatus.queued
          : HermesPastConversationStatus.available,
    ),
];
HermesHistoryImportViewState fixture(String name) =>
    HermesHistoryImportViewState(
      phase: name == 'failed'
          ? HermesHistoryListPhase.failed
          : HermesHistoryListPhase.ready,
      conversations: ['empty', 'failed'].contains(name)
          ? []
          : conversations(
              running: name == 'running',
              done: name == 'done',
              paused: name == 'paused',
            ),
      selected: name == 'select'
          ? {'fixture-0', 'fixture-1'}
          : name == 'done'
          ? {'fixture-23'}
          : {},
      hasMore: name == 'select',
      run: switch (name) {
        'running' => const HermesHistoryImportRun(done: 0, total: 24),
        'paused' => const HermesHistoryImportRun(
          done: 3,
          total: 24,
          paused: true,
        ),
        'done' => const HermesHistoryImportRun(done: 23, failed: 1, total: 24),
        _ => null,
      },
    );

class ViewController extends HermesHistoryImportController {
  ViewController(this.initial) : super('fixture');
  final HermesHistoryImportViewState initial;
  final actions = <String>[];
  @override
  HermesHistoryImportViewState build() => initial;
  void publish(HermesHistoryImportViewState next) => state = next;
  @override
  Future<void> open() async {}
  @override
  void toggle(String session) {
    actions.add('toggle');
  }

  @override
  void selectAll() {
    actions.add('all');
  }

  @override
  void clearSelection() {
    actions.add('clear');
  }

  @override
  Future<void> importSelected() async {
    actions.add('import');
  }

  @override
  Future<void> cancel() async {
    actions.add('cancel');
  }

  @override
  Future<void> resume() async {
    actions.add('resume');
  }

  @override
  Future<void> reload() async {
    actions.add('retry');
  }

  @override
  Future<void> showMore() async {
    actions.add('more');
  }
}

void main() {
  setUpAll(loadDesignGoldenFonts);
  testWidgets('large inventory stays lazy across selection and progress', (
    tester,
  ) async {
    final rows = [
      for (var i = 0; i < 500; i++)
        HermesPastConversation(
          session: 'large-$i',
          title: 'Conversation $i',
          platform: i.isEven ? 'cli' : 'telegram',
          startedAt: DateTime.utc(2025, 5, 10),
          messageCount: i + 1,
        ),
    ];
    final controller = ViewController(
      HermesHistoryImportViewState(
        phase: HermesHistoryListPhase.ready,
        conversations: rows,
      ),
    );
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      tickerModeEnabled: true,
      overrides: [
        hermesHistoryImportControllerProvider(
          'fixture',
        ).overrideWith(() => controller),
      ],
    );
    await tester.pumpAndSettle();
    expect(find.byType(SettingsRow).evaluate().length, inExclusiveRange(0, 30));
    final last = find.byKey(const ValueKey('hermes-import-row-large-499'));
    expect(last, findsNothing);

    controller.publish(
      HermesHistoryImportViewState(
        phase: HermesHistoryListPhase.ready,
        conversations: rows,
        selected: const {'large-0'},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SettingsRow).evaluate().length, inExclusiveRange(0, 30));
    expect(find.text('Import 1 conversation'), findsOneWidget);

    final semantics = tester.ensureSemantics();
    final first = find.byKey(const ValueKey('hermes-import-row-large-0'));
    expect(
      tester.getSemantics(first).getSemanticsData().flagsCollection.isChecked,
      CheckedState.isTrue,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-import-filter-cli')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('hermes-import-row-large-1')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('hermes-import-row-large-2')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('hermes-import-select-all')));
    expect(controller.actions.length, 249);
    await tester.tap(find.byKey(const ValueKey('hermes-import-filter-all')));
    await tester.pumpAndSettle();
    expect(first, findsOneWidget);
    semantics.dispose();
    controller.actions.clear();

    controller.publish(
      HermesHistoryImportViewState(
        phase: HermesHistoryListPhase.ready,
        conversations: rows,
        selected: const {'large-0'},
        run: const HermesHistoryImportRun(done: 1, total: 500),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(SettingsRow).evaluate().length, inExclusiveRange(0, 30));
    expect(last, findsNothing);
    final cancel = find.byKey(const ValueKey('hermes-import-cancel'));
    expect(cancel.hitTestable(), findsOneWidget);
    await tester.scrollUntilVisible(
      last,
      1800,
      maxScrolls: 100,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('hermes-import-scroll')),
        matching: find.byType(Scrollable),
      ),
    );
    expect(last, findsOneWidget);
    expect(find.byType(SettingsRow).evaluate().length, inExclusiveRange(0, 30));
    expect(cancel.hitTestable(), findsOneWidget);
    await tester.tap(cancel);
    expect(controller.actions, ['cancel']);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('successful list renders both sessions through the controller', (
    tester,
  ) async {
    final port = FakeHistory();
    await tester.pumpWidget(
      createTestApp(
        child: const HermesHistoryImportScreen(gatewayId: 'fixture'),
        overrides: [hermesHistoryImportPortProvider.overrideWithValue(port)],
      ),
    );
    await tester.pumpAndSettle();
    expect(port.calls, ['local', 'list:']);
    for (final session in ['private-session-a', 'private-session-b']) {
      expect(
        find.byKey(ValueKey('hermes-import-row-$session')),
        findsOneWidget,
      );
    }
    expect(find.text('private-title'), findsNWidgets(2));
    expect(find.byKey(const ValueKey('hermes-import-retry')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  for (final name in [
    'select',
    'running',
    'paused',
    'done',
    'empty',
    'failed',
  ]) {
    for (final brightness in Brightness.values) {
      for (final factor in DesignGoldenFormFactor.values) {
        testWidgets('$name ${brightness.name} ${factor.name}', (tester) async {
          prepareDesignGoldenViewport(tester, factor);
          final controller = ViewController(fixture(name));
          await pumpDesignGolden(
            tester,
            home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
            brightness: brightness,
            formFactor: factor,
            overrides: [
              hermesHistoryImportControllerProvider(
                'fixture',
              ).overrideWith(() => controller),
            ],
          );
          expect(find.byType(HermesHistoryImportView), findsOneWidget);
          await expectLater(
            find.byType(HermesHistoryImportScreen),
            matchesGoldenFile(
              'goldens/history_import_${name}_${brightness.name}_${factor.name}.png',
            ),
          );
        });
      }
    }
  }
  for (final entry in {
    'select': ('hermes-import-action', 'Import 2 conversations', 'import'),
    'running': ('hermes-import-cancel', 'Cancel', 'cancel'),
    'paused': ('hermes-import-resume', 'Resume import', 'resume'),
    'failed': ('hermes-import-retry', 'Retry', 'retry'),
  }.entries) {
    testWidgets('screen CTA and callback ${entry.key}', (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final controller = ViewController(fixture(entry.key));
      await tester.pumpWidget(
        createTestApp(
          child: const HermesHistoryImportScreen(gatewayId: 'fixture'),
          overrides: [
            hermesHistoryImportControllerProvider(
              'fixture',
            ).overrideWith(() => controller),
          ],
        ),
      );
      await tester.pump();
      final key = find.byKey(ValueKey(entry.value.$1));
      expect(key, findsOneWidget);
      expect(find.text(entry.value.$2), findsOneWidget);
      await tester.tap(key);
      await tester.pump();
      expect(controller.actions, [entry.value.$3]);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
  testWidgets('selection exposes checked Semantics, row and scroll keys', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      final controller = ViewController(fixture('select'));
      await pumpDesignGolden(
        tester,
        home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
        brightness: Brightness.light,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          hermesHistoryImportControllerProvider(
            'fixture',
          ).overrideWith(() => controller),
        ],
      );
      expect(
        find.byKey(const ValueKey('hermes-import-scroll')),
        findsOneWidget,
      );
      final row = find.byKey(const ValueKey('hermes-import-row-fixture-0'));
      expect(
        tester.getSemantics(row).getSemanticsData().flagsCollection.isChecked,
        CheckedState.isTrue,
      );
      expect(
        tester
            .getSemantics(
              find.byKey(const ValueKey('hermes-import-row-fixture-2')),
            )
            .getSemanticsData()
            .flagsCollection
            .isChecked,
        CheckedState.isFalse,
      );
      await tester.tap(row);
      expect(controller.actions, ['toggle']);
      final all = find.byKey(const ValueKey('hermes-import-select-all'));
      await tester.ensureVisible(all);
      await tester.tap(all);
      expect(controller.actions.last, 'all');
      final more = find.byKey(const ValueKey('hermes-import-show-more'));
      await tester.scrollUntilVisible(
        more,
        600,
        scrollable: find.descendant(
          of: find.byKey(const ValueKey('hermes-import-scroll')),
          matching: find.byType(Scrollable),
        ),
      );
      await tester.tap(more);
      expect(controller.actions.last, 'more');
    } finally {
      semantics.dispose();
    }
  });
  testWidgets('empty hides CTA; done failures allow selecting a retry', (
    tester,
  ) async {
    for (final name in ['empty', 'done']) {
      await tester.pumpWidget(
        createTestApp(
          child: const HermesHistoryImportScreen(gatewayId: 'fixture'),
          overrides: [
            hermesHistoryImportControllerProvider(
              'fixture',
            ).overrideWith(() => ViewController(fixture(name))),
          ],
        ),
      );
      await tester.pump();
      expect(
        find.byType(CtaButton),
        name == 'empty' ? findsNothing : findsOneWidget,
      );
      if (name == 'done') {
        expect(
          tester.widget<CtaButton>(find.byType(CtaButton)).onPressed,
          isNotNull,
        );
        expect(find.text('Import 1 conversation'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
  for (final brightness in Brightness.values) {
    for (final accent in [AccentPresets.all[4], AccentPresets.all[5]]) {
      testWidgets(
        'large text, reduced motion and keyboard ${brightness.name} ${accent.name}',
        (tester) async {
          prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
          PlatformUI.debugIsDesktopOverride = false;
          addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
          final controller = ViewController(fixture('select'));
          await tester.pumpWidget(
            createTestApp(
              theme: AppTheme.fromSeed(accent.color, brightness),
              overrides: [
                hermesHistoryImportControllerProvider(
                  'fixture',
                ).overrideWith(() => controller),
              ],
              child: const MediaQuery(
                data: MediaQueryData(
                  size: Size(412, 892),
                  textScaler: TextScaler.linear(2),
                  disableAnimations: true,
                ),
                child: HermesHistoryImportScreen(gatewayId: 'fixture'),
              ),
            ),
          );
          await tester.pump();
          for (var i = 0; i < 6; i++) {
            await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          }
          expect(FocusManager.instance.primaryFocus, isNotNull);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          expect(controller.actions, ['all']);
          expect(find.text('Import 2 conversations'), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }
  testWidgets('select all changes the screen callback to Clear', (
    tester,
  ) async {
    final rows = conversations();
    final controller = ViewController(
      HermesHistoryImportViewState(
        phase: HermesHistoryListPhase.ready,
        conversations: rows,
        selected: rows.map((c) => c.session).toSet(),
      ),
    );
    await pumpDesignGolden(
      tester,
      home: const HermesHistoryImportScreen(gatewayId: 'fixture'),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        hermesHistoryImportControllerProvider(
          'fixture',
        ).overrideWith(() => controller),
      ],
    );
    expect(find.text('Clear'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('hermes-import-select-all')));
    expect(controller.actions, ['clear']);
  });
}
