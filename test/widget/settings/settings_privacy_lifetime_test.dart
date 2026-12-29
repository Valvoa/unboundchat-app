// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/data/providers/settings_privacy_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/device_management_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_options_section.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/test_app.dart';
import '../../helpers/settings_account_authority.dart';

class _Settings extends Mock implements SettingsSyncController {}

const _wipeOk = SettingsWipeRemoteResult(
  success: true,
  conversationsDeleted: 1,
  messagesDeleted: 2,
  attachmentsDeleted: 3,
);
const _deleteOk = SettingsAttachmentDeleteResult(
  success: true,
  deletedCount: 3,
);

void main() {
  setUp(initTestPreferences);
  setUpAll(() => registerFallbackValue(TestAccountAuthority()));

  for (final code in [
    AppErrorCode.syncAuthSessionRejected,
    AppErrorCode.syncAuthCleanupPending,
  ]) {
    testWidgets(
      'wipe result $code preserves feedback and reporting ownership',
      (tester) async {
        final settings = _Settings();
        final authority = TestAccountAuthority();
        final unknown = code == AppErrorCode.syncAuthCleanupPending;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(settings.captureAccountOperationAuthority).thenReturn(authority);
        when(() => settings.wipeAllRemoteData()).thenAnswer(
          (_) async => SettingsWipeRemoteResult(
            success: false,
            errorCode: code,
            outcomeUnknown: unknown,
            conversationsDeleted: 0,
            messagesDeleted: 0,
            attachmentsDeleted: 0,
          ),
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              syncIdentityResetOfferedProvider.overrideWithValue(true),
              settingsSyncControllerProvider.overrideWithValue(settings),
              conflictCountProvider.overrideWithValue(const AsyncData(0)),
              syncQueueStatsProvider.overrideWithValue(
                AsyncData(
                  SyncQueueStats(
                    pendingCount: 0,
                    failedCount: 0,
                    totalCount: 0,
                    countByEntityType: const {},
                    countByOperation: const {},
                  ),
                ),
              ),
            ],
            child: Scaffold(
              body: SyncOptionsSection(
                onConflictsTap: () {},
                onSyncingChanged: (_) {},
                onWipeCleanup: () => fail('Unconfirmed deletion cannot finish'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final l10n = lookupAppLocalizations(const Locale('en'));
        await tester.tap(find.text(l10n.wipeCloudData));
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(FilledButton, l10n.wipeAndSignOut),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          find.text(
            unknown
                ? l10n.syncWipeOutcomeUnknown
                : l10n.syncReauthenticationRequired,
          ),
          findsOneWidget,
        );
        verifyNever(settings.clearAllSyncIds);
        verifyNever(settings.clearEncryptionKey);
        // The remote service owns the refusal. The controller and widget must
        // preserve the result without creating a second failure row.
        expect(
          lines.where(
            (line) =>
                line.contains('event=sync.remote_wipe.failed') ||
                line.contains('event=sync.cloud_wipe.failed'),
          ),
          isEmpty,
        );
        expect(authority.closed, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  for (final wipe in [true, false]) {
    testWidgets(
      '${wipe ? 'wipe' : 'attachment disable'} finishes after route disposal',
      (tester) async {
        final settings = _Settings();
        final authority = TestAccountAuthority();
        final remoteWipe = Completer<SettingsWipeRemoteResult>();
        final remoteDelete = Completer<SettingsAttachmentDeleteResult>();
        final events = <String>[];
        when(settings.captureAccountOperationAuthority).thenReturn(authority);
        when(
          () => settings.wipeAllRemoteData(),
        ).thenAnswer((_) => remoteWipe.future);
        when(
          settings.deleteAllRemoteAttachments,
        ).thenAnswer((_) => remoteDelete.future);
        when(
          settings.clearAllSyncIds,
        ).thenAnswer((_) async => events.add('ids'));
        when(
          settings.clearEncryptionKey,
        ).thenAnswer((_) async => events.add('key'));
        when(
          () => settings.signOutAllDevices(authority: any(named: 'authority')),
        ).thenAnswer((_) async => events.add('signout'));
        when(
          () => settings.setAttachmentSyncEnabled(false),
        ).thenAnswer((_) async => events.add('preference'));
        final container = ProviderContainer(
          overrides: [
            syncIdentityResetOfferedProvider.overrideWithValue(true),
            settingsSyncControllerProvider.overrideWithValue(settings),
            attachmentSyncEnabledProvider.overrideWithBuild(
              (ref, notifier) => true,
            ),
            conflictCountProvider.overrideWithValue(const AsyncData(0)),
            syncQueueStatsProvider.overrideWithValue(
              AsyncData(
                SyncQueueStats(
                  pendingCount: 0,
                  failedCount: 0,
                  totalCount: 0,
                  countByEntityType: const {},
                  countByOperation: const {},
                ),
              ),
            ),
          ],
        );
        addTearDown(container.dispose);
        final visible = ValueNotifier(true);
        addTearDown(visible.dispose);
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: createTestApp(
              overrides: const [],
              child: Scaffold(
                body: ValueListenableBuilder<bool>(
                  valueListenable: visible,
                  builder: (_, show, _) => !show
                      ? const SizedBox.shrink()
                      : wipe
                      ? SyncOptionsSection(
                          onConflictsTap: () {},
                          onSyncingChanged: (_) {},
                          onWipeCleanup: () => fail('Disposed UI callback'),
                        )
                      : DeviceManagementSection(
                          userEmail: 'account@example.test',
                          onSignOut: () {},
                          showAttachmentToggle: true,
                        ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.text(wipe ? 'Wipe Cloud Data' : 'Sync Attachments'),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.widgetWithText(
            FilledButton,
            wipe ? 'Wipe & Sign Out All' : 'Delete',
          ),
        );
        await tester.pump();
        visible.value = false;
        await tester.pump();
        if (wipe) {
          remoteWipe.complete(_wipeOk);
        } else {
          remoteDelete.complete(_deleteOk);
        }
        await tester.pump();
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(events, wipe ? ['ids', 'signout'] : ['preference']);
        verifyNever(settings.clearEncryptionKey);
        expect(authority.closed, isTrue);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }

  test('overlapping privacy intent is blocked and logged', () async {
    final settings = _Settings();
    final authority = TestAccountAuthority();
    final remote = Completer<SettingsWipeRemoteResult>();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    when(settings.captureAccountOperationAuthority).thenReturn(authority);
    when(() => settings.wipeAllRemoteData()).thenAnswer((_) => remote.future);
    final container = ProviderContainer(
      overrides: [settingsSyncControllerProvider.overrideWithValue(settings)],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      settingsPrivacyControllerProvider.notifier,
    );
    final active = controller.wipeCloudData();
    await expectLater(controller.wipeCloudData(), throwsStateError);
    await expectLater(
      controller.setAttachmentSyncEnabled(false),
      throwsStateError,
    );
    expect(lines.join('\n'), contains('event=sync.remote_wipe.blocked'));
    expect(lines.join('\n'), contains('event=sync.attachment_cycle.blocked'));
    remote.complete(
      const SettingsWipeRemoteResult(
        success: false,
        conversationsDeleted: 0,
        messagesDeleted: 0,
        attachmentsDeleted: 0,
      ),
    );
    expect((await active).success, isFalse);
  });

  for (final wipe in [true, false]) {
    test('privacy timeout stays unknown (wipe: $wipe)', () async {
      final settings = _Settings();
      final authority = TestAccountAuthority();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(settings.captureAccountOperationAuthority).thenReturn(authority);
      when(
        () => settings.wipeAllRemoteData(),
      ).thenThrow(TimeoutException('private-canary'));
      when(
        settings.deleteAllRemoteAttachments,
      ).thenThrow(TimeoutException('private-canary'));
      final container = ProviderContainer(
        overrides: [settingsSyncControllerProvider.overrideWithValue(settings)],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        settingsPrivacyControllerProvider.notifier,
      );
      await expectLater(
        wipe
            ? controller.wipeCloudData()
            : controller.setAttachmentSyncEnabled(false),
        throwsA(isA<TimeoutException>()),
      );
      expect(
        lines.join('\n'),
        contains('event=sync.${wipe ? 'remote_wipe' : 'cycle'}.timed_out'),
      );
      expect(lines.join('\n'), isNot(contains('private-canary')));
      expect(authority.closed, isTrue);
      verifyNever(settings.clearAllSyncIds);
      verifyNever(() => settings.setAttachmentSyncEnabled(false));
    });
  }

  for (final stage in ['ids', 'signout', 'preference', 'stale']) {
    test('privacy finalization $stage failure is logged and retryable', () async {
      final settings = _Settings();
      final authority = TestAccountAuthority();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(settings.captureAccountOperationAuthority).thenReturn(authority);
      when(() => settings.wipeAllRemoteData()).thenAnswer((_) async {
        if (stage == 'stale') authority.current = false;
        return _wipeOk;
      });
      when(
        settings.deleteAllRemoteAttachments,
      ).thenAnswer((_) async => _deleteOk);
      Future<void> step(String name) async {
        if (stage == name) throw StateError('private-canary');
      }

      when(settings.clearAllSyncIds).thenAnswer((_) => step('ids'));
      when(
        () => settings.signOutAllDevices(authority: any(named: 'authority')),
      ).thenAnswer((_) => step('signout'));
      when(
        () => settings.setAttachmentSyncEnabled(false),
      ).thenAnswer((_) => step('preference'));
      final container = ProviderContainer(
        overrides: [settingsSyncControllerProvider.overrideWithValue(settings)],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        settingsPrivacyControllerProvider.notifier,
      );
      await expectLater(
        stage == 'preference'
            ? controller.setAttachmentSyncEnabled(false)
            : controller.wipeCloudData(),
        throwsStateError,
      );
      expect(authority.closed, isTrue);
      expect(container.read(settingsPrivacyControllerProvider), isFalse);
      expect(
        lines.join('\n'),
        contains(
          'event=sync.${stage == 'preference' ? 'attachment_delete' : 'cloud_wipe'}.failed',
        ),
      );
      expect(lines.join('\n'), isNot(contains('private-canary')));
      verifyNever(settings.clearEncryptionKey);
      if (stage == 'stale') {
        verifyNever(settings.clearAllSyncIds);
      }
    });
  }
}
