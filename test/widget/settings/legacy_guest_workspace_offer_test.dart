// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';

import '../../helpers/production_v34_database_fixture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://127.0.0.1:54321',
      publishableKey: 'test.anon.key',
      debug: false,
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
    );
  });

  testWidgets(
    'completed authenticated migration renders child on the first frame',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(identity, 'legacy_guest_workspace_choice_v1'):
            'automatic_import_completed',
      });
      final preferences = await SharedPreferences.getInstance();
      var detectionCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspacePreferencesProvider.overrideWithValue(
              preferences,
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith((_) async {
              detectionCalls++;
              return const LegacyGuestWorkspaceDetection(
                hasLegacyData: true,
                rowCount: 1,
                targetIsEmpty: true,
                choice: null,
              );
            }),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Migrated account workspace')),
          ),
        ),
      );

      expect(find.text('Migrated account workspace'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(detectionCalls, 0);
    },
  );

  testWidgets('never-signed-in Guest renders the child without migration UI', (
    tester,
  ) async {
    const identity = LocalDataIdentity.guest();
    var detectionCalls = 0;
    var importCalls = 0;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith((_) async {
            detectionCalls++;
            return const LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 7,
              targetIsEmpty: true,
              choice: null,
              automaticImportEligible: true,
            );
          }),
          legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
            bool manualRetry = false,
          }) {
            importCalls++;
            throw StateError('Guest import must not run');
          }),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Guest workspace child')),
        ),
      ),
    );

    expect(find.text('Guest workspace child'), findsOneWidget);
    expect(
      find.text(
        'Guest workspace import could not be completed. '
        'Your original data is unchanged.',
      ),
      findsNothing,
    );

    await tester.pumpAndSettle();

    expect(detectionCalls, 0);
    expect(importCalls, 0);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Guest workspace'), findsNothing);
  });

  testWidgets('sign-out hides an authenticated automatic import failure', (
    tester,
  ) async {
    final authenticatedIdentity = LocalDataIdentity.authenticated(
      'account-user',
    );
    const guestIdentity = LocalDataIdentity.guest();
    late _TestIdentityNotifier identityNotifier;
    var importCalls = 0;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(() {
            identityNotifier = _TestIdentityNotifier(authenticatedIdentity);
            return identityNotifier;
          }),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(authenticatedIdentity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => const LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 7,
              targetIsEmpty: true,
              choice: null,
              automaticImportEligible: true,
            ),
          ),
          legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
            bool manualRetry = false,
          }) {
            importCalls++;
            throw StateError('simulated import failure');
          }),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Current workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(importCalls, 1);
    expect(
      find.text(
        'Guest workspace import could not be completed. '
        'Your original data is unchanged.',
      ),
      findsOneWidget,
    );
    expect(find.text('Current workspace'), findsNothing);

    identityNotifier.setIdentity(guestIdentity);
    await tester.pump();

    expect(find.text('Current workspace'), findsOneWidget);
    expect(
      find.text(
        'Guest workspace import could not be completed. '
        'Your original data is unchanged.',
      ),
      findsNothing,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(importCalls, 1);
  });

  testWidgets(
    'upgrade matrix: v34 never-signed-in Guest remains the active workspace',
    (tester) async {
      const guestIdentity = LocalDataIdentity.guest();
      late Directory root;
      late File guestFile;
      late List<int> guestBytesBefore;
      await tester.runAsync(() async {
        root = await Directory.systemTemp.createTemp(
          'legacy-guest-only-matrix-',
        );
        guestFile = File('${root.path}/chatapp.sqlite');
        final guest = AppDatabase.forTesting(
          NativeDatabase(guestFile),
          localDataIdentity: guestIdentity,
          databaseFileOverride: guestFile,
        );
        await insertTestConversation(
          guest,
          title: 'Never signed in Guest conversation',
        );
        await rewindToProductionV34(guest);
        await guest.close();
        guestBytesBefore = await guestFile.readAsBytes();
      });
      var detectionCalls = 0;
      var importCalls = 0;

      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              localDataIdentityProvider.overrideWith(
                () => _TestIdentityNotifier(guestIdentity),
              ),
              localDataSyncConfirmationProvider.overrideWith(
                () => _TestSyncConfirmationNotifier(guestIdentity),
              ),
              legacyGuestWorkspaceDetectionProvider.overrideWith((_) async {
                detectionCalls++;
                return const LegacyGuestWorkspaceDetection(
                  hasLegacyData: true,
                  rowCount: 1,
                  targetIsEmpty: true,
                  choice: null,
                  automaticImportEligible: true,
                );
              }),
              legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
                bool manualRetry = false,
              }) {
                importCalls++;
                return Future.value(
                  const LegacyGuestImportResult(
                    outcome: LegacyGuestImportOutcome
                        .importedAwaitingSyncConfirmation,
                  ),
                );
              }),
            ],
            child: const LegacyGuestWorkspaceOffer(
              child: Scaffold(
                key: ValueKey('guest-workspace-probe'),
                body: Text('Guest workspace active'),
              ),
            ),
          ),
        );
        final guestProbe = find.byKey(const ValueKey('guest-workspace-probe'));
        // Guest bypasses migration synchronously. Assert the first frame,
        // rather than allowing a frame-count window to hide a startup gate.

        expect(detectionCalls, 0);
        expect(importCalls, 0);
        expect(
          guestProbe,
          findsOneWidget,
          reason: 'Guest startup must publish its child on the first frame',
        );
        expect(
          find.descendant(
            of: guestProbe,
            matching: find.text('Guest workspace active'),
          ),
          findsOneWidget,
        );
        late List<int> guestBytesAfter;
        await tester.runAsync(() async {
          guestBytesAfter = await guestFile.readAsBytes();
        });
        expect(guestBytesAfter, guestBytesBefore);
      } finally {
        await tester.runAsync(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
      }
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  testWidgets(
    'offers explicit Guest import after sign-in when the account is empty',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 7,
        targetIsEmpty: true,
        choice: null,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Guest workspace'), findsOneWidget);
      expect(find.textContaining('read-only Guest workspace'), findsOneWidget);
      expect(find.text('Keep separate'), findsOneWidget);
      expect(find.text('Import into this account'), findsOneWidget);
      expect(find.text('Account workspace'), findsOneWidget);
    },
  );

  testWidgets('explicit import shows the shared progress overlay', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final identity = LocalDataIdentity.authenticated('account-user');
    late Directory root;
    late File guestFile;
    late File targetFile;
    late AppDatabase target;
    await tester.runAsync(() async {
      root = await Directory.systemTemp.createTemp('manual-import-progress-');
      guestFile = File('${root.path}/chatapp.sqlite');
      targetFile = File(
        '${root.path}/chatapp.account.${identity.namespace}.sqlite',
      );
      final guest = AppDatabase.forTesting(
        NativeDatabase(guestFile),
        localDataIdentity: const LocalDataIdentity.guest(),
        databaseFileOverride: guestFile,
      );
      await insertTestConversation(guest, title: 'Manual import progress');
      await guest.close();
      target = AppDatabase.forTesting(
        NativeDatabase(targetFile),
        localDataIdentity: identity,
        databaseFileOverride: targetFile,
      );
      await target.customSelect('SELECT 1').getSingle();
    });
    final importCompleter = Completer<LegacyGuestImportResult>();
    final service = LegacyGuestWorkspaceService(
      targetIdentity: identity,
      targetDatabase: target,
      syncQueueManager: SyncQueueManager(target),
      ownershipGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => identity.userId,
      ),
      replaceDatabase:
          ({
            required prepare,
            required install,
            required canResumePreviousDatabase,
            finalizeBeforeCommit,
            rollbackSidecars,
            onStage,
          }) async => const LocalDataPartitionOperationResult.success(),
      hasAnyRemoteSyncRows: () async => false,
      databaseFileResolver: (candidate) async =>
          candidate.isGuest ? guestFile : targetFile,
      encryptedSnapshotCreator: (source, destination, _) async {
        await source.copy(destination.path);
      },
      portableSnapshotCreator: (source, destination, _) async =>
          throw StateError('test importer should replace the service import'),
      appVersionReader: () async => '1.5.98+500',
    );
    addTearDown(() async {
      await target.close();
      if (await root.exists()) await root.delete(recursive: true);
    });

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => const LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 1,
              targetIsEmpty: true,
              choice: null,
            ),
          ),
          legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
        ],
        child: Consumer(
          builder: (context, ref, _) => Scaffold(
            body: FilledButton(
              onPressed: () => unawaited(
                showLegacyGuestWorkspaceDetails(
                  context: context,
                  ref: ref,
                  detection: const LegacyGuestWorkspaceDetection(
                    hasLegacyData: true,
                    rowCount: 1,
                    targetIsEmpty: true,
                    choice: null,
                  ),
                  importGuestWorkspace: () => importCompleter.future,
                ),
              ),
              child: const Text('Open manual import'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open manual import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import into this account'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();

    expect(
      find.byKey(const ValueKey('legacy-guest-import-progress')),
      findsOneWidget,
    );
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Checking your data'), findsOneWidget);

    importCompleter.complete(
      const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      ),
    );
    await tester.pumpAndSettle();
  });

  testWidgets('explicit import completion ignores a disposed widget ref', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    final target = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    addTearDown(target.close);
    final service = LegacyGuestWorkspaceService(
      targetIdentity: identity,
      targetDatabase: target,
      syncQueueManager: SyncQueueManager(target),
      ownershipGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => identity.userId,
      ),
      replaceDatabase:
          ({
            required prepare,
            required install,
            required canResumePreviousDatabase,
            finalizeBeforeCommit,
            rollbackSidecars,
            onStage,
          }) async => const LocalDataPartitionOperationResult.success(),
      hasAnyRemoteSyncRows: () async => false,
      choiceWriter: (_, _) async => true,
    );
    final importCompleter = Completer<LegacyGuestImportResult>();
    var showDetailsLauncher = true;
    late StateSetter setHostState;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceServiceProvider.overrideWithValue(service),
        ],
        child: StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return Scaffold(
              body: showDetailsLauncher
                  ? Consumer(
                      builder: (context, ref, _) => FilledButton(
                        onPressed: () => unawaited(
                          showLegacyGuestWorkspaceDetails(
                            context: context,
                            ref: ref,
                            detection: const LegacyGuestWorkspaceDetection(
                              hasLegacyData: true,
                              rowCount: 1,
                              targetIsEmpty: true,
                              choice: null,
                            ),
                            importGuestWorkspace: () => importCompleter.future,
                          ),
                        ),
                        child: const Text('Open manual import'),
                      ),
                    )
                  : const Text('Details launcher unmounted'),
            );
          },
        ),
      ),
    );
    await tester.tap(find.text('Open manual import'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Import into this account'));
    await tester.pump();

    setHostState(() => showDetailsLauncher = false);
    await tester.pump();
    importCompleter.complete(
      const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
  });

  testWidgets('details completion ignores a disposed offer widget ref', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: true,
      choice: null,
    );
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var showOffer = true;
    late StateSetter setHostState;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
        ],
        child: StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return showOffer
                ? const LegacyGuestWorkspaceOffer(
                    child: Scaffold(body: Text('Account workspace')),
                  )
                : const Scaffold(body: Text('Offer unmounted'));
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Guest workspace'), findsOneWidget);
    setHostState(() => showOffer = false);
    await tester.pump();

    expect(find.text('Offer unmounted'), findsOneWidget);
    await tester.tap(find.text('Keep separate'));
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(
      logLines.where(
        (line) => line.contains(
          'event=${LogEvents.settingsLegacyGuestWorkspacePromptDegraded.id}',
        ),
      ),
      isEmpty,
    );
  });

  testWidgets(
    'offers backup-only Guest state even when the workspace has zero rows',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 0,
        targetIsEmpty: true,
        choice: null,
        hasBackupConfiguration: true,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Empty account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Guest workspace'), findsOneWidget);
      expect(
        find.textContaining('any saved backup encryption setup'),
        findsOneWidget,
      );
      expect(
        find.textContaining('automatic backups were enabled'),
        findsOneWidget,
      );
      expect(find.text('Import into this account'), findsOneWidget);
    },
  );

  testWidgets('backup conflict is reported once without offering overwrite', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 0,
      targetIsEmpty: true,
      choice: null,
      hasBackupConfiguration: true,
      hasTargetBackupConflict: true,
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Account workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('existing encryption is not overwritten'),
      findsOneWidget,
    );
    expect(find.text('Import into this account'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 1));

    expect(
      find.textContaining('existing encryption is not overwritten'),
      findsNothing,
    );
    expect(find.text('Account workspace'), findsOneWidget);
  });

  testWidgets(
    'eligible upgrade imports automatically before exposing the empty account',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 7,
        targetIsEmpty: true,
        choice: null,
        automaticImportEligible: true,
      );
      final importCompleter = Completer<LegacyGuestImportResult>();
      var importCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
            legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
              bool manualRetry = false,
            }) {
              importCalls++;
              return importCompleter.future;
            }),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Empty account workspace')),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(importCalls, 1);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byKey(const ValueKey('legacy-guest-import-progress')),
            )
            .value,
        isNotNull,
      );
      expect(find.text('Updating application data...'), findsOneWidget);
      expect(find.text('Checking your data'), findsOneWidget);
      expect(find.text('Empty account workspace'), findsNothing);
      expect(find.text('Guest workspace'), findsNothing);

      importCompleter.complete(
        const LegacyGuestImportResult(
          outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
        ),
      );
      await tester.pumpAndSettle();

      expect(importCalls, 1);
      expect(find.text('Empty account workspace'), findsOneWidget);
      expect(find.text('Guest workspace'), findsNothing);
    },
  );

  testWidgets(
    'missing-profile mirror recovery keeps Home data, session, and sync gate',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 7,
        targetIsEmpty: false,
        choice: LegacyGuestWorkspaceChoice.automaticImportCompleted,
      );
      late _TestIdentityNotifier identityNotifier;
      late _TestSyncConfirmationNotifier confirmationNotifier;
      var resumeCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(() {
              identityNotifier = _TestIdentityNotifier(identity);
              return identityNotifier;
            }),
            localDataSyncConfirmationProvider.overrideWith(() {
              confirmationNotifier = _TestSyncConfirmationNotifier(
                identity,
                required: true,
              );
              return confirmationNotifier;
            }),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
            legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
              () async {
                resumeCalls++;
                return const LegacyGuestSyncConfirmationResult(
                  outcome:
                      LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
                  enqueuedCount: 0,
                );
              },
            ),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Home: imported conversation')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(resumeCalls, 1);
      expect(find.text('Home: imported conversation'), findsOneWidget);
      expect(identityNotifier.currentIdentity, identity);
      expect(identityNotifier.currentIdentity.isAuthenticated, isTrue);
      expect(confirmationNotifier.confirmationRequired, isTrue);
      expect(find.text('Sync imported data?'), findsNothing);
      expect(find.text('Sync Now'), findsNothing);
    },
  );

  testWidgets('verified owned mirror resumes without showing a sync modal', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: false,
      choice: LegacyGuestWorkspaceChoice.importCompleted,
    );
    late _TestSyncConfirmationNotifier confirmationNotifier;
    var resumeCalls = 0;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(() {
            confirmationNotifier = _TestSyncConfirmationNotifier(
              identity,
              required: true,
            );
            return confirmationNotifier;
          }),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
          legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
            () async {
              resumeCalls++;
              confirmationNotifier.markCleared();
              return const LegacyGuestSyncConfirmationResult(
                outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
                enqueuedCount: 0,
              );
            },
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Migrated account workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(resumeCalls, 1);
    expect(find.text('Migrated account workspace'), findsOneWidget);
    expect(find.text('Sync imported data?'), findsNothing);
    expect(find.text('Sync Now'), findsNothing);
  });

  testWidgets('failed automatic import never exposes an empty account', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: true,
      choice: null,
      automaticImportEligible: true,
    );
    var importCalls = 0;
    var exportCalls = 0;
    final manualRetryValues = <bool>[];

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
          legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
            bool manualRetry = false,
          }) {
            importCalls++;
            manualRetryValues.add(manualRetry);
            throw StateError('simulated import failure');
          }),
          legacyGuestWorkspaceLogExporterProvider.overrideWithValue(() async {
            exportCalls++;
          }),
        ],
        child: const MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(4)),
          child: LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Account workspace')),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(importCalls, 1);
    expect(manualRetryValues, [false]);
    expect(find.text('Guest workspace'), findsNothing);
    expect(find.text('Import into this account'), findsNothing);
    expect(find.text('Account workspace'), findsNothing);
    expect(
      find.text(
        'Guest workspace import could not be completed. '
        'Your original data is unchanged.',
      ),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('legacy-guest-import-keep-separate')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('legacy-guest-import-retry')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('legacy-guest-import-export-logs')),
      findsOneWidget,
    );
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Export Logs'), findsOneWidget);
    expect(find.byType(Material), findsWidgets);

    await tester.tap(
      find.byKey(const ValueKey('legacy-guest-import-export-logs')),
    );
    await tester.pump();
    expect(exportCalls, 1);

    await tester.tap(find.byKey(const ValueKey('legacy-guest-import-retry')));
    await tester.pumpAndSettle();
    expect(importCalls, 2);
    expect(manualRetryValues, [false, true]);
    expect(find.text('Account workspace'), findsNothing);
  });

  testWidgets('manual retry completion ignores a disposed widget ref', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: true,
      choice: LegacyGuestWorkspaceChoice.automaticImportRequested,
      automaticImportAttemptsExhausted: true,
      automaticImportAttemptsExhaustedOnCurrentVersion: true,
    );
    final importCompleter = Completer<LegacyGuestImportResult>();
    final logLines = <String>[];
    AppLogger.instance.installSessionSink(logLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var showOffer = true;
    late StateSetter setHostState;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
          legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
            bool manualRetry = false,
          }) {
            expect(manualRetry, isTrue);
            return importCompleter.future;
          }),
        ],
        child: StatefulBuilder(
          builder: (context, setState) {
            setHostState = setState;
            return showOffer
                ? const LegacyGuestWorkspaceOffer(
                    child: Scaffold(body: Text('Account workspace')),
                  )
                : const Scaffold(body: Text('Offer unmounted'));
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('legacy-guest-import-retry')));
    await tester.pump();

    setHostState(() => showOffer = false);
    await tester.pump();
    importCompleter.complete(
      const LegacyGuestImportResult(
        outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
      ),
    );
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(
      logLines.where(
        (line) =>
            line.contains(
              'event=${LogEvents.settingsLegacyGuestWorkspacePromptDegraded.id}',
            ) &&
            line.contains('phase=manual_retry_completion'),
      ),
      isEmpty,
    );
  });

  testWidgets(
    'install failure rollback renders recovery UI when detection refresh fails',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      var detectionCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith((_) async {
              detectionCalls++;
              if (detectionCalls > 1) {
                throw StateError('database provider graph is rebuilding');
              }
              return const LegacyGuestWorkspaceDetection(
                hasLegacyData: true,
                rowCount: 7,
                targetIsEmpty: true,
                choice: null,
                automaticImportEligible: true,
              );
            }),
            legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
              bool manualRetry = false,
            }) async {
              return const LegacyGuestImportResult(
                outcome: LegacyGuestImportOutcome.installFailedRolledBack,
                rollbackSnapshotRetained: true,
              );
            }),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Empty account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(detectionCalls, greaterThan(1));
      expect(tester.takeException(), isNull);
      expect(
        find.text(
          'Guest workspace import could not be completed. '
          'Your original data is unchanged.',
        ),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('legacy-guest-import-retry')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('legacy-guest-import-export-logs')),
        findsOneWidget,
      );
      expect(find.text('Empty account workspace'), findsNothing);
    },
  );

  testWidgets(
    'persisted automatic-attempt exhaustion shows recovery choices directly',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 2000,
        targetIsEmpty: true,
        choice: LegacyGuestWorkspaceChoice.automaticImportRequested,
        automaticImportAttemptsExhausted: true,
      );
      var importCalls = 0;
      var exportCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
            legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
              bool manualRetry = false,
            }) async {
              importCalls++;
              return const LegacyGuestImportResult(
                outcome: LegacyGuestImportOutcome.explicitChoiceRequired,
              );
            }),
            legacyGuestWorkspaceLogExporterProvider.overrideWithValue(() async {
              exportCalls++;
            }),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Empty account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(importCalls, 0);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text('Empty account workspace'), findsNothing);
      expect(
        find.text(
          'A previous update attempt did not finish on an earlier version '
          'of the app. The app has been updated since — you can try again.',
        ),
        findsOneWidget,
      );
      expect(find.byIcon(AppIcons.errorOutline), findsNothing);
      expect(find.byIcon(AppIcons.infoOutline), findsOneWidget);
      expect(
        find.byKey(const ValueKey('legacy-guest-import-keep-separate')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('legacy-guest-import-retry')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('legacy-guest-import-export-logs')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const ValueKey('legacy-guest-import-export-logs')),
      );
      await tester.pump();
      expect(exportCalls, 1);
    },
  );

  testWidgets('current-version attempt exhaustion remains an error card', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 2000,
      targetIsEmpty: true,
      choice: LegacyGuestWorkspaceChoice.automaticImportRequested,
      automaticImportAttemptsExhausted: true,
      automaticImportAttemptsExhaustedOnCurrentVersion: true,
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Empty account workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text(
        'Guest workspace import could not be completed. '
        'Your original data is unchanged.',
      ),
      findsOneWidget,
    );
    expect(find.byIcon(AppIcons.errorOutline), findsOneWidget);
    expect(find.byIcon(AppIcons.infoOutline), findsNothing);
  });

  testWidgets('manual completion still offers explicit sync confirmation', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: false,
      choice: LegacyGuestWorkspaceChoice.importCompleted,
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity, required: true),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
          legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
            () async => const LegacyGuestSyncConfirmationResult(
              outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
              enqueuedCount: 0,
            ),
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Migrated account workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync imported data?'), findsOneWidget);
    expect(find.text('Sync Now'), findsOneWidget);
  });

  testWidgets(
    'confirmed imported-data sync advances to unlock on the rebuilt pass',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final identity = LocalDataIdentity.authenticated('account-user');
      late _TestSyncConfirmationNotifier confirmationNotifier;
      var unlockAttempts = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(() {
              confirmationNotifier = _TestSyncConfirmationNotifier(
                identity,
                required: true,
              );
              return confirmationNotifier;
            }),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => const LegacyGuestWorkspaceDetection(
                hasLegacyData: true,
                rowCount: 7,
                targetIsEmpty: false,
                choice: LegacyGuestWorkspaceChoice.importCompleted,
              ),
            ),
            legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
              () async => const LegacyGuestSyncConfirmationResult(
                outcome:
                    LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
                enqueuedCount: 0,
              ),
            ),
            legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(
              () async {
                confirmationNotifier.markCleared();
                return const LegacyGuestSyncConfirmationResult(
                  outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
                  enqueuedCount: 7,
                );
              },
            ),
            syncUnlockStateProvider.overrideWith((ref) {
              final confirmation = ref.watch(localDataSyncConfirmationProvider);
              return confirmation.isRequired
                  ? const SyncUnlockState.notApplicable(
                      SyncUnlockNotApplicableReason.syncDisabled,
                    )
                  : const SyncUnlockState.unlockRequired(
                      SyncUnlockReason.keyMaterialAbsent,
                    );
            }),
            syncUnlockAttemptHandlerProvider.overrideWithValue((_) async {
              unlockAttempts++;
              return const SyncUnlockAttemptResult(
                status: SyncUnlockAttemptStatus.unlocked,
              );
            }),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Merge success')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Merge success'), findsOneWidget);
      expect(find.text('Sync imported data?'), findsOneWidget);
      expect(find.text('Enter Passphrase'), findsNothing);

      await tester.tap(find.text('Sync Now'));
      await tester.pumpAndSettle();

      expect(find.text('Sync imported data?'), findsNothing);
      expect(find.text('Enter Passphrase'), findsOneWidget);
      expect(unlockAttempts, 0);
    },
  );

  testWidgets('Keep Local does not advance into the unlock prompt', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final identity = LocalDataIdentity.authenticated('account-user');

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity, required: true),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => const LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 7,
              targetIsEmpty: false,
              choice: LegacyGuestWorkspaceChoice.importCompleted,
            ),
          ),
          legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
            () async => const LegacyGuestSyncConfirmationResult(
              outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
              enqueuedCount: 0,
            ),
          ),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.unlockRequired(
              SyncUnlockReason.keyMaterialAbsent,
            ),
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Merge success')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync imported data?'), findsOneWidget);
    expect(find.text('Enter Passphrase'), findsNothing);
    await tester.tap(find.text('Keep Local'));
    await tester.pumpAndSettle();

    expect(find.text('Enter Passphrase'), findsNothing);
  });

  testWidgets('confirmation gate never exposes an early unlock prompt', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final identity = LocalDataIdentity.authenticated('account-user');

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity, required: true),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => const LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 7,
              targetIsEmpty: false,
              choice: LegacyGuestWorkspaceChoice.importCompleted,
            ),
          ),
          legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
            () async => const LegacyGuestSyncConfirmationResult(
              outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
              enqueuedCount: 0,
            ),
          ),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.notApplicable(
              SyncUnlockNotApplicableReason.syncDisabled,
            ),
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Merge success')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync imported data?'), findsOneWidget);
    expect(find.text('Enter Passphrase'), findsNothing);
  });

  testWidgets('full-screen Guest gate suppresses the root unlock prompt', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final identity = LocalDataIdentity.authenticated('account-user');
    final detection = Completer<LegacyGuestWorkspaceDetection>();

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) => detection.future,
          ),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.unlockRequired(
              SyncUnlockReason.keyMaterialAbsent,
            ),
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Account workspace')),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Account workspace'), findsNothing);
    expect(find.text('Enter Passphrase'), findsNothing);
  });

  testWidgets(
    'cloud confirmation failure is not labeled as an import failure',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 7,
        targetIsEmpty: false,
        choice: LegacyGuestWorkspaceChoice.importCompleted,
      );
      var confirmationCalls = 0;

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity, required: true),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
            legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
              () async => const LegacyGuestSyncConfirmationResult(
                outcome:
                    LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
                enqueuedCount: 0,
              ),
            ),
            legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(() {
              confirmationCalls++;
              throw TimeoutException('simulated remote inventory failure');
            }),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Migrated account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Sync Now'));
      await tester.pumpAndSettle();

      expect(confirmationCalls, 1);
      expect(find.text('Sync error'), findsOneWidget);
      expect(
        find.text(
          'Guest workspace import could not be completed. '
          'Your original data is unchanged.',
        ),
        findsNothing,
      );
    },
  );

  testWidgets('re-offers an interrupted import request for an empty target', (
    tester,
  ) async {
    final identity = LocalDataIdentity.authenticated('account-user');
    const detection = LegacyGuestWorkspaceDetection(
      hasLegacyData: true,
      rowCount: 7,
      targetIsEmpty: true,
      choice: LegacyGuestWorkspaceChoice.importRequested,
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () => _TestIdentityNotifier(identity),
          ),
          localDataSyncConfirmationProvider.overrideWith(
            () => _TestSyncConfirmationNotifier(identity),
          ),
          legacyGuestWorkspaceDetectionProvider.overrideWith(
            (_) async => detection,
          ),
        ],
        child: const LegacyGuestWorkspaceOffer(
          child: Scaffold(body: Text('Account workspace')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Guest workspace'), findsOneWidget);
    expect(find.text('Import into this account'), findsOneWidget);
  });

  testWidgets(
    'waits for the authenticated database partition before offering import',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 7,
        targetIsEmpty: true,
        choice: null,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataPartitionAccessProvider.overrideWith(
              () => _TestPartitionAccessNotifier(),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Guest workspace'), findsNothing);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(LegacyGuestWorkspaceOffer)),
      );
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pumpAndSettle();

      expect(find.text('Guest workspace'), findsOneWidget);
      expect(find.text('Import into this account'), findsOneWidget);
    },
  );

  testWidgets(
    'does not offer import after the user chose to keep it separate',
    (tester) async {
      final identity = LocalDataIdentity.authenticated('account-user');
      const detection = LegacyGuestWorkspaceDetection(
        hasLegacyData: true,
        rowCount: 7,
        targetIsEmpty: true,
        choice: LegacyGuestWorkspaceChoice.keepGuestOnly,
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              () => _TestIdentityNotifier(identity),
            ),
            localDataSyncConfirmationProvider.overrideWith(
              () => _TestSyncConfirmationNotifier(identity),
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => detection,
            ),
          ],
          child: const LegacyGuestWorkspaceOffer(
            child: Scaffold(body: Text('Account workspace')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Guest workspace'), findsNothing);
      expect(find.text('Account workspace'), findsOneWidget);
    },
  );
}

final class _TestIdentityNotifier extends LocalDataIdentityNotifier {
  _TestIdentityNotifier(this.identity);

  final LocalDataIdentity identity;

  @override
  LocalDataIdentity build() => identity;

  void setIdentity(LocalDataIdentity identity) {
    state = identity;
  }

  LocalDataIdentity get currentIdentity => state;
}

final class _TestPartitionAccessNotifier
    extends LocalDataPartitionAccessNotifier {
  @override
  LocalDataPartitionAccess build() => LocalDataPartitionAccess.switching;
}

final class _TestSyncConfirmationNotifier
    extends LocalDataSyncConfirmationNotifier {
  _TestSyncConfirmationNotifier(this.identity, {this.required = false});

  final LocalDataIdentity identity;
  final bool required;

  @override
  LocalDataSyncConfirmationState build() =>
      LocalDataSyncConfirmationState(identity: identity, isRequired: required);

  void markCleared() {
    state = LocalDataSyncConfirmationState(
      identity: identity,
      isRequired: false,
    );
  }

  bool get confirmationRequired => state.isRequired;
}
