// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';

void main() {
  final l10n = AppLocalizationsDe();
  final phaseLabels = [
    l10n.legacyGuestWorkspacePhaseCheckingData,
    l10n.legacyGuestWorkspacePhasePreparing,
    l10n.legacyGuestWorkspacePhaseCopyingFiles,
    l10n.legacyGuestWorkspacePhaseFinishing,
  ];

  Future<ValueNotifier<LegacyGuestImportProgress?>> pumpOverlay(
    WidgetTester tester, {
    required bool reduceMotion,
  }) async {
    final progress = ValueNotifier<LegacyGuestImportProgress?>(null);
    addTearDown(progress.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light,
        locale: const Locale('de'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: reduceMotion),
          child: child!,
        ),
        home: ValueListenableBuilder(
          valueListenable: progress,
          builder: (context, current, _) => LegacyGuestImportProgressOverlay(
            phase:
                current?.selectPhase(
                  checkingYourData: 0,
                  preparing: 1,
                  copyingYourFiles: 2,
                  finishing: 3,
                ) ??
                0,
            value: 0,
          ),
        ),
      ),
    );
    return progress;
  }

  List<String> rowLabels(WidgetTester tester) => [
    for (var index = 0; index < phaseLabels.length; index++)
      tester
          .getSemantics(find.byKey(ValueKey('staged-progress-step-$index')))
          .label,
  ];

  testWidgets('stage events move the German checklist through each phase', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    final progress = await pumpOverlay(tester, reduceMotion: true);

    expect(find.text(l10n.legacyGuestWorkspaceUpdatingData), findsOneWidget);
    for (final label in phaseLabels) {
      expect(find.text(label), findsOneWidget);
    }
    expect(rowLabels(tester), [
      '${phaseLabels[0]}, ${l10n.stagedProgressStepInProgress}',
      '${phaseLabels[1]}, ${l10n.stagedProgressStepWaiting}',
      '${phaseLabels[2]}, ${l10n.stagedProgressStepWaiting}',
      '${phaseLabels[3]}, ${l10n.stagedProgressStepWaiting}',
    ]);
    expect(find.byIcon(AppIcons.checkCircle), findsNothing);

    progress.value = const LegacyGuestImportProgress(
      stage: LegacyGuestImportStage.copyingOwnedFiles,
      processed: 3,
      total: 208,
    );
    await tester.pump();

    expect(rowLabels(tester), [
      '${phaseLabels[0]}, ${l10n.stagedProgressStepDone}',
      '${phaseLabels[1]}, ${l10n.stagedProgressStepDone}',
      '${phaseLabels[2]}, ${l10n.stagedProgressStepInProgress}',
      '${phaseLabels[3]}, ${l10n.stagedProgressStepWaiting}',
    ]);
    // Reduced motion swaps each marker in the same frame, with no crossfade
    // leaving the previous marker on screen.
    expect(find.byIcon(AppIcons.checkCircle), findsNWidgets(2));
    expect(find.byIcon(AppIcons.radioButtonChecked), findsOneWidget);
    expect(find.byIcon(AppIcons.radioButtonUnchecked), findsOneWidget);

    progress.value = const LegacyGuestImportProgress(
      stage: LegacyGuestImportStage.replacingDatabaseFile,
    );
    await tester.pump();

    expect(
      rowLabels(tester).last,
      '${phaseLabels[3]}, ${l10n.stagedProgressStepInProgress}',
    );
    expect(find.byIcon(AppIcons.checkCircle), findsNWidgets(3));
    expect(
      tester.getSemantics(
        find.byKey(const ValueKey('legacy-guest-import-progress')),
      ),
      matchesSemantics(
        label:
            '${l10n.legacyGuestWorkspaceUpdatingData} '
            '${l10n.legacyGuestWorkspacePhaseFinishing}',
        isLiveRegion: true,
      ),
    );
    handle.dispose();
  });

  testWidgets('full motion crossfades the stage marker', (tester) async {
    final progress = await pumpOverlay(tester, reduceMotion: false);

    progress.value = const LegacyGuestImportProgress(
      stage: LegacyGuestImportStage.creatingPortableStage,
    );
    await tester.pump();

    // Mid-transition the finished row shows both its old and new marker.
    expect(find.byIcon(AppIcons.checkCircle), findsOneWidget);
    expect(find.byIcon(AppIcons.radioButtonChecked), findsNWidgets(2));
    await tester.pumpAndSettle();
    expect(find.byIcon(AppIcons.radioButtonChecked), findsOneWidget);
  });
}
