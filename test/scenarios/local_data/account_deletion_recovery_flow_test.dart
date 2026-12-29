// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../helpers/local_data_boundary_router_harness.dart';
import '../../helpers/recording_browser_profile_engine.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/local_data/riverpod_local_data_partition_hooks.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

final class _IdentityPersistence implements LocalDataIdentityPersistence {
  _IdentityPersistence(this.value);

  LocalDataIdentity value;

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async => value = identity;
}

final class _ConfirmationPersistence
    implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

final class _ErasureIntentPersistence
    implements LocalDataAccountErasureIntentPersistence {
  _ErasureIntentPersistence(this.value);

  LocalDataAccountErasureIntent? value;

  @override
  Future<LocalDataAccountErasureIntent> create(
    LocalDataIdentity identity, {
    bool requireAbsent = false,
    void Function()? requireCurrent,
  }) async {
    requireCurrent?.call();
    if (requireAbsent) throw StateError('Intent already exists');
    return value!;
  }

  @override
  Future<LocalDataAccountErasureIntent?> read({
    bool mayBeAbandoned = false,
  }) async => value;

  @override
  Future<void> clear(LocalDataAccountErasureIntent intent) async {
    if (value != intent) throw StateError('wrong deletion intent');
    value = null;
  }
}

final class _DeletionHooks implements LocalDataPartitionHooks {
  var accountEraseCalls = 0;

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> cancelChatStreamingIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {}

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {
    accountEraseCalls++;
  }

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {}

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'pending remote deletion preserves account data until exact retry',
    () async {
      final account = LocalDataIdentity.authenticated('scenario-account');
      final identityPersistence = _IdentityPersistence(account);
      final hooks = _DeletionHooks();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            identityPersistence,
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _ConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var remoteAttempts = 0;
      var finalized = false;

      final pending = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async {
          remoteAttempts++;
          if (remoteAttempts == 1) {
            throw const RemoteAccountDeletionPending();
          }
        },
        clearAuthStorage: () async {},
        finalizeDeletion: () async => finalized = true,
      );

      expect(pending.status, LocalDataPartitionStatus.switching);
      expect(pending.activeIdentity, account);
      expect(hooks.accountEraseCalls, 0);
      expect(finalized, isFalse);

      expect(await controller.retryFailedOperation(), isTrue);
      expect(remoteAttempts, 2);
      expect(hooks.accountEraseCalls, 1);
      expect(finalized, isTrue);
      expect(identityPersistence.value, const LocalDataIdentity.guest());
      expect(
        container.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.ready,
      );
    },
  );

  testWidgets(
    'ordinary loading does not create a provisional Guest controller',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: LocalDataBoundary(isError: false)),
        ),
      );
      expect(container.exists(localDataPartitionControllerProvider), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('pending deletion reuses the progress screen after restart', (
    tester,
  ) async {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.200',
      buildNumber: '585',
      buildSignature: '',
    );
    final account = LocalDataIdentity.authenticated('restored-account');
    final intent = _ErasureIntentPersistence(
      LocalDataAccountErasureIntent(
        identity: account,
        capability: 'same-capability',
      ),
    );
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          _IdentityPersistence(account),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _ConfirmationPersistence(),
        ),
        localDataAccountErasureIntentPersistenceProvider.overrideWithValue(
          intent,
        ),
        localDataPartitionHooksProvider.overrideWithValue(_DeletionHooks()),
      ],
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final owner = createStartupAccountRecovery(
      container,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
        throw const RemoteAccountDeletionPending(
          retryDelay: Duration(minutes: 18),
        );
      },
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      owner.dispose();
      container.dispose();
    });
    unawaited(owner.retry());
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: LocalDataBoundary(isError: false)),
        ),
      ),
    );
    await tester.pump();
    final l10n = AppLocalizations.of(
      tester.element(find.byType(LocalDataBoundary)),
    )!;
    expect(find.text(l10n.startupTakingLonger), findsOneWidget);
    expect(find.text(l10n.startupFailedTitle), findsNothing);
    expect(find.text(l10n.startupNothingDeleted), findsNothing);
    expect(find.byKey(const ValueKey('startup_retry')), findsNothing);
    expect(
      logs.join('\n'),
      isNot(contains('event=ui.startup_failure.observed')),
    );
    expect(intent.value, isNotNull);
    owner.dispose();
  });

  testWidgets('pending deletion boundary opens the log dialog in the router', (
    tester,
  ) async {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.200',
      buildNumber: '585',
      buildSignature: '',
    );
    PlatformUI.debugIsDesktopOverride = true;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    final account = LocalDataIdentity.authenticated('restored-account');
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          _IdentityPersistence(account),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _ConfirmationPersistence(),
        ),
        localDataAccountErasureIntentPersistenceProvider.overrideWithValue(
          _ErasureIntentPersistence(
            LocalDataAccountErasureIntent(
              identity: account,
              capability: 'same-capability',
            ),
          ),
        ),
        localDataPartitionHooksProvider.overrideWithValue(_DeletionHooks()),
      ],
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final owner = createStartupAccountRecovery(
      container,
      deleteRemoteAccount: (_, {required bool retryHermesCleanup}) async {
        throw const RemoteAccountDeletionPending(
          retryDelay: Duration(minutes: 18),
        );
      },
    );
    final harness = LocalDataBoundaryRouterHarness(isError: false);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      owner.dispose();
      container.dispose();
      harness.dispose();
    });
    unawaited(owner.retry());
    await tester.pump();
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: harness.app()),
    );
    await tester.pump();
    final l10n = harness.l10n(tester);
    expect(find.text(l10n.startupTakingLonger), findsOneWidget);
    expect(find.text(l10n.startupSaveLog), findsNothing);

    await tester.pump(const Duration(seconds: 120));
    await harness.openLogExport(tester);
    await harness.cancelLogExport(tester);

    expect(
      logs.join('\n'),
      isNot(
        contains('event=${LogEvents.settingsDiagnosticLogsExportStarted.id}'),
      ),
    );
    owner.dispose();
  });

  testWidgets(
    'blocked startup mounts the real Try again boundary and resumes once tapped',
    (tester) async {
      final account = LocalDataIdentity.authenticated('paused-account');
      final identityPersistence = _IdentityPersistence(account);
      final intentPersistence = _ErasureIntentPersistence(
        LocalDataAccountErasureIntent(
          identity: account,
          capability: 'same-capability',
        ),
      );
      final hooks = _DeletionHooks();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            identityPersistence,
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _ConfirmationPersistence(),
          ),
          localDataAccountErasureIntentPersistenceProvider.overrideWithValue(
            intentPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
      });
      var remoteAttempts = 0;
      final requestIntents = <bool>[];

      final resumed = await resumePendingLocalAccountErasure(
        container,
        deleteRemoteAccount:
            (intent, {required bool retryHermesCleanup}) async {
              expect(intent.capability, 'same-capability');
              requestIntents.add(retryHermesCleanup);
              remoteAttempts++;
              if (remoteAttempts == 1) {
                throw const RemoteAccountDeletionPending(
                  retryDelay: Duration(seconds: 5),
                  retryable: false,
                  pausedReason: RemoteAccountDeletionPausedReason
                      .automaticRetriesExhausted,
                );
              }
            },
      );

      expect(resumed, account);
      expect(requestIntents, [false]);
      expect(container.read(localDataIdentityProvider), account);
      expect(
        container.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.error,
      );
      expect(hooks.accountEraseCalls, 0);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(
            localizationsDelegates: [
              AppLocalizations.delegate,
              GlobalMaterialLocalizations.delegate,
              GlobalWidgetsLocalizations.delegate,
              GlobalCupertinoLocalizations.delegate,
            ],
            supportedLocales: [Locale('en')],
            home: Scaffold(body: LocalDataBoundary(isError: true)),
          ),
        ),
      );

      final retry = find.byKey(const ValueKey('startup_retry'));
      expect(retry, findsOneWidget);
      expect(
        find.descendant(of: retry, matching: find.text('Try again')),
        findsOneWidget,
      );
      await tester.tap(retry);
      await tester.pumpAndSettle();

      expect(remoteAttempts, 2);
      expect(requestIntents, [false, true]);
      expect(hooks.accountEraseCalls, 1);
      expect(intentPersistence.value, isNull);
      expect(identityPersistence.value, const LocalDataIdentity.guest());
      expect(
        container.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.ready,
      );
    },
  );
}
