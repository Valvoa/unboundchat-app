// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/restore_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/backup_progress_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/backup_restore_omission_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';
import 'package:unboundchat/shared/providers/pending_backup_restore.dart';
import 'package:unboundchat/shared/widgets/backup_restore_completion_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/mock_settings_backup_controller.dart';
import '../../helpers/test_app.dart';

enum _Ending { cancel, back, identityChange, navigatorDisposal, accept }

const _path = '/synthetic/import.unboundbackup';
const _fileId = 'synthetic-cloud-object';
const _displayName = 'Synthetic attachment sentinel.pdf';
const _privateTitle = 'Synthetic private conversation sentinel';
final _l10n = AppLocalizationsEn();

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async => initTestPreferences());

  testWidgets('omitted attachment counts scroll above the restore action', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const BackupRestoreCompletionHost(child: Scaffold()),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(BackupRestoreCompletionHost)),
    );
    final pending = container.read(pendingBackupRestoreProvider.notifier);
    await pending.run(
      () async => RestoreResult.partial(
        summary: const RestorePartialSummary(
          restoredAttachmentCount: 2,
          omittedSharedBasenameCount: 1,
          omittedMissingPayloadCount: 1,
        ),
      ),
    );
    pending.presentationClosed(container.read(pendingBackupRestoreProvider)!);
    await tester.pumpAndSettle();
    expect(find.text(_l10n.restoreComplete), findsOneWidget);
    await expectDialogScroll(tester, keyboard: 280);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  for (final ending in _Ending.values) {
    testWidgets('imported partial restore resolves $ending', (tester) async {
      final controller = MockSettingsBackupController();
      final graphReady = ValueNotifier(true);
      addTearDown(graphReady.dispose);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final decisions = <bool?>[];
      final committed = Completer<RestoreResult>();
      var releases = 0;
      when(controller.pickBackupFile).thenAnswer(
        (_) async => SettingsImportedBackupFile.owned(
          filePath: _path,
          cleanup: () async => releases++,
        ),
      );
      when(
        () => controller.isBackupFileEncrypted(_path),
      ).thenAnswer((_) async => false);
      when(
        () => controller.restoreFromFile(
          filePath: _path,
          securityKey: null,
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).thenAnswer((invocation) async {
        final confirm =
            invocation.namedArguments[#confirmPartialRestore]
                as RestorePartialConfirmation;
        final token =
            invocation.namedArguments[#cancellationToken]
                as RestoreCancellationToken;
        const summary = RestorePartialSummary(
          restoredAttachmentCount: 2,
          omittedSharedBasenameCount: 1,
          omittedMissingPayloadCount: 1,
        );
        final decision = await confirm(
          RestorePartialPreview(
            summary: summary,
            omissions: [
              for (final (id, reason)
                  in RestoreAttachmentOmissionReason.values.indexed)
                RestoreAttachmentOmission(
                  attachmentId: id,
                  fileName: _displayName,
                  conversationId: id,
                  conversationTitle: '$_privateTitle $id',
                  reason: reason,
                ),
            ],
          ),
        );
        decisions.add(decision);
        if (decision != true) {
          return RestoreResult.failure('cancelled', BackupErrorType.cancelled);
        }
        expect(token.markPointOfNoReturn(), isTrue);
        return committed.future;
      });

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            settingsBackupControllerProvider.overrideWithValue(controller),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (_, child) => ValueListenableBuilder<bool>(
              valueListenable: graphReady,
              builder: (_, ready, _) => ready
                  ? child!
                  : const Scaffold(body: Text('Partition boundary')),
            ),
            home: const BackupRestoreCompletionHost(
              child: RestoreScreen(source: RestoreSource.file),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(RestoreScreen)),
      );
      await tester.tap(find.widgetWithText(CtaButton, _l10n.restore));
      await tester.pumpAndSettle();

      final dialog = find.byType(BackupRestoreOmissionDialog);
      final accept = find.descendant(
        of: dialog,
        matching: find.widgetWithText(
          AppDialogButton,
          _l10n.backupRestoreWithoutOmittedAttachments,
        ),
      );
      final cancel = find.descendant(
        of: dialog,
        matching: find.widgetWithText(AppDialogButton, _l10n.cancel),
      );
      expect(dialog, findsOneWidget);
      for (final id in [0, 1]) {
        final label = '$_displayName ($_privateTitle $id)';
        expect(find.text(label), findsOneWidget);
        expect(tester.getSemantics(find.text(label)).label, contains(label));
      }
      expect(decisions, isEmpty);
      expect(releases, 0);
      for (final action in [
        (accept, _l10n.backupRestoreWithoutOmittedAttachments),
        (cancel, _l10n.cancel),
      ]) {
        final node = tester.getSemantics(action.$1);
        expect(node.label, action.$2);
        expect(node.flagsCollection.isButton, isTrue);
        expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      }

      switch (ending) {
        case _Ending.cancel:
          await tester.tap(cancel);
        case _Ending.back:
          await tester.binding.handlePopRoute();
        case _Ending.identityChange:
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('other-account'));
        case _Ending.navigatorDisposal:
          graphReady.value = false;
        case _Ending.accept:
          await tester.tap(accept);
      }
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(decisions, [
        switch (ending) {
          _Ending.accept => true,
          _Ending.cancel => false,
          _ => null,
        },
      ]);
      if (ending == _Ending.accept) {
        expect(
          find.byType(BackupProgressDialog<RestoreResult>),
          findsOneWidget,
        );
        graphReady.value = false;
        await tester.pumpAndSettle();
        expect(find.byType(RestoreScreen), findsNothing);
        expect(releases, 0);
        committed.complete(
          RestoreResult.partial(
            summary: const RestorePartialSummary(
              restoredAttachmentCount: 2,
              omittedSharedBasenameCount: 1,
              omittedMissingPayloadCount: 1,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(releases, 1);
        graphReady.value = true;
        await tester.pumpAndSettle();
        expect(find.text(_l10n.restoreComplete), findsOneWidget);
        expect(
          find.text(
            '2 attachments were left out.\n\n${_l10n.restoreCompleteMessage}',
          ),
          findsOneWidget,
        );
        expect(find.text(_l10n.restoreCompleteMessage), findsNothing);
      } else {
        if (ending == _Ending.navigatorDisposal) {
          expect(releases, 1);
          expect(
            container.read(pendingBackupRestoreProvider)?.result?.errorType,
            BackupErrorType.cancelled,
          );
          graphReady.value = true;
          await tester.pumpAndSettle();
        }
        expect(find.byType(BackupProgressDialog<RestoreResult>), findsNothing);
        expect(find.text(_l10n.restoreComplete), findsNothing);
        expect(
          find.text(_l10n.restoreFailed(_l10n.unknownError)),
          findsNothing,
        );
      }
      if (ending != _Ending.accept && ending != _Ending.identityChange) {
        expect(
          lines.where(
            (line) =>
                line.contains('event=${LogEvents.backupRestoreCancelled.id}'),
          ),
          hasLength(1),
        );
      }
      expect(lines.join('\n'), isNot(contains(_displayName)));
      expect(lines.join('\n'), isNot(contains(_privateTitle)));
      expect(container.read(pendingBackupRestoreProvider), isNull);
    });
  }

  testWidgets('cloud restore forwards consent and shows the singular count', (
    tester,
  ) async {
    final controller = MockSettingsBackupController();
    final decisions = <bool?>[];
    final backup = CloudBackupInfo(
      id: _fileId,
      fileName: 'cloud.unboundbackup',
      createdAt: DateTime(2026, 12, 2),
      fileSize: 1024,
    );
    when(
      () => controller.restoreFromCloud(
        fileId: _fileId,
        providerType: CloudProviderType.googleDrive,
        securityKey: 'synthetic-key',
        onProgress: any(named: 'onProgress'),
        cancellationToken: any(named: 'cancellationToken'),
        confirmPartialRestore: any(named: 'confirmPartialRestore'),
      ),
    ).thenAnswer((invocation) async {
      final confirm =
          invocation.namedArguments[#confirmPartialRestore]
              as RestorePartialConfirmation;
      const summary = RestorePartialSummary(
        restoredAttachmentCount: 0,
        omittedSharedBasenameCount: 0,
        omittedMissingPayloadCount: 1,
      );
      final approved = await confirm(
        RestorePartialPreview(
          summary: summary,
          omissions: const [
            RestoreAttachmentOmission(
              attachmentId: 1,
              fileName: _displayName,
              conversationId: null,
              conversationTitle: null,
              reason: RestoreAttachmentOmissionReason.missingPayload,
            ),
          ],
        ),
      );
      decisions.add(approved);
      return approved == true
          ? RestoreResult.partial(summary: summary)
          : RestoreResult.failure('cancelled', BackupErrorType.cancelled);
    });

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          nativeGoogleAuthAvailableProvider.overrideWithValue(true),
          cloudBackupsProvider(
            CloudProviderType.googleDrive,
          ).overrideWithValue(AsyncData([backup])),
          settingsBackupControllerProvider.overrideWithValue(controller),
        ],
        child: const BackupRestoreCompletionHost(
          child: RestoreScreen(source: RestoreSource.googleDrive),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PillChip, _l10n.restore));
    await tester.pumpAndSettle();
    expect(find.text(_l10n.backupRestoreOmissionTitle), findsNothing);
    expect(decisions, isEmpty);
    await tester.enterText(find.byType(TextField), 'synthetic-key');
    await tester.tap(find.widgetWithText(AppDialogButton, 'OK'));
    await tester.pumpAndSettle();
    expect(find.text(_displayName), findsOneWidget);
    expect(decisions, isEmpty);
    await tester.tap(find.text(_l10n.backupRestoreWithoutOmittedAttachments));
    await tester.pumpAndSettle();

    expect(decisions, [true]);
    expect(find.text(_l10n.restoreComplete), findsOneWidget);
    expect(
      find.text(
        '1 attachment was left out.\n\n${_l10n.restoreCompleteMessage}',
      ),
      findsOneWidget,
    );
  });
}
