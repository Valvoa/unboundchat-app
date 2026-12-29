// SPDX-License-Identifier: MIT
import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph, SemanticsAction;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/initial_sync_choice_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/radio_card.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  _largeTextConfirmationTests();

  Future<void> pumpDialog(
    WidgetTester tester, {
    required SettingsCloudDataStats cloudStats,
    required InitialSyncChoiceMode mode,
    bool keepDeviceOffered = false,
  }) {
    return tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: InitialSyncChoiceDialog(
            localConversationCount: 3,
            cloudStats: cloudStats,
            mode: mode,
            keepDeviceOffered: keepDeviceOffered,
          ),
        ),
      ),
    );
  }

  const pausedNote =
      "Keeping this device's data replaces the cloud copy, which can leave "
      'sync stuck right now, so it is paused while we fix it. Cancel keeps '
      "sync off and leaves this device's chats as they are.";
  const choiceWarning =
      "The data you don't choose will be permanently deleted. "
      'This cannot be undone.';

  for (final mode in InitialSyncChoiceMode.values) {
    testWidgets(
      '${mode.name}: Keep Device stays visible but disabled while wiping is '
      'paused',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await pumpDialog(
          tester,
          cloudStats: const SettingsCloudDataStats(
            conversationCount: 2,
            messageCount: 5,
          ),
          mode: mode,
        );

        final keepDevice = find.widgetWithText(
          RadioCard<InitialSyncChoice?>,
          'Keep Device',
        );
        expect(keepDevice, findsOneWidget);
        final data = tester.getSemantics(keepDevice).getSemanticsData();
        expect(data.flagsCollection.isEnabled, Tristate.isFalse);
        expect(data.hasAction(SemanticsAction.tap), isFalse);
        expect(find.text(pausedNote), findsOneWidget);
        final initialSetup = mode == InitialSyncChoiceMode.initialSetup;
        // Keep Cloud still replaces this device's chats; the preselected
        // Keep all deletes nothing.
        expect(
          find.text(choiceWarning),
          initialSetup ? findsNothing : findsOneWidget,
        );

        await tester.tap(keepDevice, warnIfMissed: false);
        await tester.pump();
        expect(
          find.widgetWithText(AppDialogButton, 'Keep Device'),
          findsNothing,
        );
        if (!initialSetup) {
          final action = tester.widget<AppDialogButton>(
            find.widgetWithText(AppDialogButton, 'Continue'),
          );
          expect(action.onPressed, isNull, reason: 'nothing was selected');
        }

        await tester.tap(find.text('Keep Cloud').first);
        await tester.pump();
        expect(
          tester
              .widget<AppDialogButton>(
                find.widgetWithText(AppDialogButton, 'Keep Cloud'),
              )
              .onPressed,
          isNotNull,
        );
        expect(find.text(choiceWarning), findsOneWidget);
        // One line when it opened; choosing and rebuilding add none.
        expect(
          logs.where((line) => line.contains('event=sync.remote_wipe.blocked')),
          [
            allOf(
              contains('reason=identity_reset_paused'),
              contains(switch (mode) {
                InitialSyncChoiceMode.initialSetup => 'entry=initial_setup',
                InitialSyncChoiceMode.generationReconciliation =>
                  'entry=reconciliation',
              }),
            ),
          ],
        );
        semantics.dispose();
      },
    );
  }

  testWidgets('Keep Device can be chosen once wiping is offered', (
    tester,
  ) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await pumpDialog(
      tester,
      cloudStats: const SettingsCloudDataStats(
        conversationCount: 2,
        messageCount: 5,
      ),
      mode: InitialSyncChoiceMode.initialSetup,
      keepDeviceOffered: true,
    );
    expect(find.text(pausedNote), findsNothing);
    expect(logs.where((line) => line.contains('remote_wipe')), isEmpty);

    await tester.tap(
      find.widgetWithText(RadioCard<InitialSyncChoice?>, 'Keep Device'),
    );
    await tester.pump();
    expect(
      tester
          .widget<AppDialogButton>(
            find.widgetWithText(AppDialogButton, 'Keep Device'),
          )
          .onPressed,
      isNotNull,
    );
    expect(find.text(choiceWarning), findsOneWidget);
  });

  testWidgets('initial setup offers Keep all first, preselected, with counts', (
    tester,
  ) async {
    await pumpDialog(
      tester,
      cloudStats: const SettingsCloudDataStats(
        conversationCount: 2,
        messageCount: 5,
      ),
      mode: InitialSyncChoiceMode.initialSetup,
    );

    final cards = tester
        .widgetList<RadioCard<InitialSyncChoice?>>(
          find.byType(RadioCard<InitialSyncChoice?>),
        )
        .toList();
    expect(cards.map((card) => card.value), [
      InitialSyncChoice.keepBoth,
      InitialSyncChoice.cloudWins,
      InitialSyncChoice.deviceWins,
    ]);
    expect(cards.first.groupValue, InitialSyncChoice.keepBoth);
    expect(cards.first.title, 'Keep All Conversations');
    expect(
      cards.first.subtitle,
      'Conversations from this device and from the cloud are combined. '
      'Some may appear twice.',
    );
    expect(
      find.text('3 conversations on this device · 2 in the cloud'),
      findsOneWidget,
    );
    expect(find.text('Data Conflict'), findsOneWidget);
    final action = tester.widget<AppDialogButton>(
      find.widgetWithText(AppDialogButton, 'Keep All Conversations'),
    );
    expect(action.variant, AppDialogButtonVariant.primary);
    expect(action.onPressed, isNotNull);
    expect(find.text(choiceWarning), findsNothing);
  });

  testWidgets('Keep all pops without confirmation; Keep Cloud still confirms', (
    tester,
  ) async {
    final results = <InitialSyncChoice?>[];
    Future<void> open() async {
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
    }

    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async => results.add(
                await showAppDialog<InitialSyncChoice>(
                  context: context,
                  builder: (_) => const InitialSyncChoiceDialog(
                    localConversationCount: 3,
                    cloudStats: SettingsCloudDataStats(
                      conversationCount: 2,
                      messageCount: 5,
                    ),
                  ),
                ),
              ),
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await open();
    await tester.tap(
      find.widgetWithText(AppDialogButton, 'Keep All Conversations'),
    );
    await tester.pump();
    expect(find.text(_deleteLabel), findsNothing);
    await tester.pumpAndSettle();
    expect(results, [InitialSyncChoice.keepBoth]);
    expect(find.byType(InitialSyncChoiceDialog), findsNothing);

    await open();
    await tester.tap(find.text('Keep Cloud').first);
    await tester.pump();
    await tester.tap(find.widgetWithText(AppDialogButton, 'Keep Cloud'));
    await tester.pumpAndSettle();
    expect(find.text(_deleteLabel), findsOneWidget);
    expect(results, hasLength(1), reason: 'Keep Cloud waits for confirmation');
    await tester.tap(find.text(_deleteLabel));
    await tester.pumpAndSettle();
    expect(results, [InitialSyncChoice.keepBoth, InitialSyncChoice.cloudWins]);
  });

  testWidgets('Keep all stays selectable while Keep Device is paused', (
    tester,
  ) async {
    await pumpDialog(
      tester,
      cloudStats: const SettingsCloudDataStats(
        conversationCount: 2,
        messageCount: 5,
      ),
      mode: InitialSyncChoiceMode.initialSetup,
    );
    await tester.tap(find.text('Keep Cloud').first);
    await tester.pump();
    expect(find.text(choiceWarning), findsOneWidget);

    await tester.tap(
      find.widgetWithText(
        RadioCard<InitialSyncChoice?>,
        'Keep All Conversations',
      ),
    );
    await tester.pump();
    expect(
      tester
          .widget<AppDialogButton>(
            find.widgetWithText(AppDialogButton, 'Keep All Conversations'),
          )
          .onPressed,
      isNotNull,
    );
    expect(find.text(choiceWarning), findsNothing);
  });

  for (final cloudStats in const [
    SettingsCloudDataStats(conversationCount: 0, messageCount: 0),
    SettingsCloudDataStats(conversationCount: 2, messageCount: 5),
  ]) {
    final cloudKind = cloudStats.hasData ? 'non-empty' : 'empty';
    testWidgets(
      'generation reconciliation with $cloudKind cloud keeps neutral choice '
      'copy and omits the both-sides claim',
      (tester) async {
        await pumpDialog(
          tester,
          cloudStats: cloudStats,
          mode: InitialSyncChoiceMode.generationReconciliation,
        );

        expect(find.text('Data Conflict'), findsOneWidget);
        expect(find.text('3 conversations'), findsOneWidget);
        expect(find.byType(RadioCard<InitialSyncChoice?>), findsNWidgets(2));
        expect(find.text('Keep All Conversations'), findsNothing);
        expect(
          tester
              .widget<AppDialogButton>(
                find.widgetWithText(AppDialogButton, 'Continue'),
              )
              .onPressed,
          isNull,
          reason: 'nothing is preselected',
        );
        expect(
          find.text(
            '${cloudStats.conversationCount} conversations, '
            '${cloudStats.messageCount} messages',
          ),
          findsOneWidget,
        );
        expect(find.text('Keep Cloud'), findsOneWidget);
        expect(
          find.widgetWithText(RadioCard<InitialSyncChoice?>, 'Keep Device'),
          findsOneWidget,
        );
        expect(
          find.text(
            'Both this device and the cloud have existing data. '
            'Choose which data to keep.',
          ),
          findsNothing,
        );
      },
    );
  }

  testWidgets('initial setup retains the both-sides conflict description', (
    tester,
  ) async {
    await pumpDialog(
      tester,
      cloudStats: const SettingsCloudDataStats(
        conversationCount: 2,
        messageCount: 5,
      ),
      mode: InitialSyncChoiceMode.initialSetup,
    );

    expect(
      find.text(
        'Both this device and the cloud have existing data. '
        'Choose which data to keep.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('cloud choice changes the primary action to danger', (
    tester,
  ) async {
    await pumpDialog(
      tester,
      cloudStats: const SettingsCloudDataStats(
        conversationCount: 2,
        messageCount: 5,
      ),
      mode: InitialSyncChoiceMode.initialSetup,
    );
    await tester.tap(find.text('Keep Cloud').first);
    await tester.pump();
    final action = tester.widget<AppDialogButton>(
      find.widgetWithText(AppDialogButton, 'Keep Cloud'),
    );
    expect(action.variant, AppDialogButtonVariant.destructive);
  });

  for (final factor in DesignGoldenFormFactor.values) {
    for (final brightness in Brightness.values) {
      final size = factor == DesignGoldenFormFactor.mobile
          ? 'phone'
          : 'desktop';
      final mode = brightness == Brightness.light ? 'light' : 'dark';
      testWidgets('initial sync $size $mode golden', (tester) async {
        prepareDesignGoldenViewport(tester, factor);
        await pumpDesignGolden(
          tester,
          home: const Scaffold(
            body: Center(
              child: Dialog(
                child: InitialSyncChoiceDialog(
                  localConversationCount: 3,
                  cloudStats: SettingsCloudDataStats(
                    conversationCount: 2,
                    messageCount: 5,
                  ),
                ),
              ),
            ),
          ),
          brightness: brightness,
          formFactor: factor,
        );
        await expectLater(
          find.byType(Scaffold),
          matchesGoldenFile('goldens/initial_sync_${mode}_$size.png'),
        );
      });
    }
  }

  testWidgets('generation reconciliation light phone golden', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      home: const Scaffold(
        body: Center(
          child: Dialog(
            child: InitialSyncChoiceDialog(
              localConversationCount: 3,
              cloudStats: SettingsCloudDataStats(
                conversationCount: 2,
                messageCount: 5,
              ),
              mode: InitialSyncChoiceMode.generationReconciliation,
            ),
          ),
        ),
      ),
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
    );
    await expectLater(
      find.byType(Scaffold),
      matchesGoldenFile('goldens/initial_sync_reconciliation_light_phone.png'),
    );
  });
}

void _largeTextConfirmationTests() {
  testWidgets('large-text sync confirmation shows the complete delete label', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await _pumpDeleteConfirmation(tester);
      final action = find.widgetWithText(AppDialogButton, _deleteLabel);
      final data = tester.getSemantics(action).getSemanticsData();
      expect(data.label, _deleteLabel);
      expect(data.hasAction(SemanticsAction.tap), isTrue);
    } finally {
      semantics.dispose();
    }
    final paragraph = tester.renderObject<RenderParagraph>(
      find.text(_deleteLabel),
    );
    expect(paragraph.didExceedMaxLines, isFalse);
    expect(
      paragraph
          .getBoxesForSelection(
            const TextSelection(
              baseOffset: 0,
              extentOffset: _deleteLabel.length,
            ),
          )
          .map((box) => box.top)
          .toSet(),
      hasLength(2),
    );
  });
  testWidgets('large-text sync confirmation preserves a just-fitting warning', (
    tester,
  ) async {
    await _pumpDeleteConfirmation(tester);
    final dialog = find.byType(AppDialog).last;
    final delete = find.widgetWithText(AppDialogButton, _deleteLabel);
    final cancel = find.descendant(
      of: dialog,
      matching: find.widgetWithText(AppDialogButton, 'Cancel'),
    );
    // At this width the actions stack. Cancel gives the height of the
    // original one-line destructive button in the same typography.
    final legacyDialogHeight =
        tester.getSize(dialog).height -
        tester.getSize(delete).height +
        tester.getSize(cancel).height;
    tester.view.physicalSize = Size(
      _confirmationWidth,
      legacyDialogHeight.ceilToDouble() + AppLayout.dialogHeightInset + 2,
    );
    await tester.pumpAndSettle();

    final viewport = find.descendant(
      of: dialog,
      matching: find.byType(SingleChildScrollView),
    );
    final warning = find.textContaining('This will permanently delete');
    final visible = tester.getRect(viewport);
    final warningBounds = tester.getRect(warning);
    expect(warningBounds.top, greaterThanOrEqualTo(visible.top));
    expect(warningBounds.bottom, lessThanOrEqualTo(visible.bottom));
    expect(delete.hitTestable(), findsOneWidget);
    expect(
      tester
          .renderObject<RenderParagraph>(find.text(_deleteLabel))
          .didExceedMaxLines,
      isTrue,
    );
  });
}

const _deleteLabel = 'Delete & Continue';
const _confirmationWidth = 320.0;

Future<void> _pumpDeleteConfirmation(WidgetTester tester) async {
  tester.view.physicalSize = const Size(_confirmationWidth, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          textScaler: const TextScaler.linear(2),
          disableAnimations: true,
        ),
        child: child!,
      ),
      home: const Scaffold(
        body: InitialSyncChoiceDialog(
          localConversationCount: 3,
          cloudStats: SettingsCloudDataStats(
            conversationCount: 2,
            messageCount: 5,
          ),
        ),
      ),
    ),
  );
  // The preselected Keep all card can push Keep Cloud below the fold.
  await tester.ensureVisible(find.text('Keep Cloud').first);
  await tester.pump();
  await tester.tap(find.text('Keep Cloud').first);
  await tester.pump();
  await tester.tap(
    find.widgetWithText(AppDialogButton, 'Keep Cloud').hitTestable(),
  );
  await tester.pumpAndSettle();
}
