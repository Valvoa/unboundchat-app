// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import '../helpers/test_database.dart';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/home_shell_gate.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

final class _MockBackupService extends Mock implements BackupService {}

final class _MockS3BackupProvider extends Mock implements S3BackupProvider {}

final class _MockAppLifecycleService extends Mock
    implements AppLifecycleService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final failure in <Object>[
    PlatformException(
      code: 'PRIVATE_NOTIFICATION_CANARY',
      message: 'PRIVATE_NOTIFICATION_CANARY',
    ),
    MissingPluginException('PRIVATE_NOTIFICATION_CANARY'),
    Exception('PRIVATE_NOTIFICATION_CANARY'),
  ]) {
    test(
      'notification initialization failure remains visible with a reason',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await initializeHomeShellAgentNotifications(
          () async => throw failure,
          isCurrent: () => false,
        );
        final line = logs.singleWhere(
          (line) => line.contains(
            'event=agent.run_notification_initialization.failed',
          ),
        );
        expect(line, contains('reason='));
        expect(
          line,
          contains(
            'errorCode=${failure is MissingPluginException ? 'platform_plugin_missing' : 'agent_notification_initialization_failed'}',
          ),
        );
        expect(line, contains('elapsedMs='));
        expect(line, contains('operationId='));
        expect(logs.join(), isNot(contains('PRIVATE_NOTIFICATION_CANARY')));
        expect(
          logs.join(),
          isNot(contains('event=agent.run_notification_initialization.ok')),
        );
      },
    );
  }

  test(
    'notification timeout retains unknown outcome and the startup owner',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await initializeHomeShellAgentNotifications(
        () async => throw TimeoutException('PRIVATE_NOTIFICATION_CANARY'),
        isCurrent: () => true,
      );
      final line = logs.singleWhere(
        (line) => line.contains(
          'event=agent.run_notification_initialization.timed_out',
        ),
      );
      expect(line, contains('reason=deadline_exceeded'));
      expect(line, contains('errorCode=operation_timed_out'));
      expect(
        logs.join(),
        isNot(contains('event=agent.run_notification_initialization.failed')),
      );
      expect(logs.join(), isNot(contains('PRIVATE_NOTIFICATION_CANARY')));
    },
  );

  for (final current in [false, true]) {
    test(
      'notification initialization joins its actual lifetime before terminal',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final pending = Completer<void>();
        final work = initializeHomeShellAgentNotifications(
          () => pending.future,
          isCurrent: () => current,
        );
        expect(logs, hasLength(1));
        expect(
          logs.single,
          contains('event=agent.run_notification_initialization.started'),
        );
        pending.complete();
        await work;
        expect(
          logs.last,
          contains(
            'event=agent.run_notification_initialization.${current ? 'ok' : 'cancelled'}',
          ),
        );
      },
    );
  }

  test(
    'startup settles costs then expires waits before interrupted recovery',
    () async {
      final db = createTestDatabase();
      final repository = AgentRunRepository(db);
      final expired = await repository.createRun(
        query: 'test',
        title: 'test',
        metadata: {
          agentPermissionsMetadataKey: AgentPermissionState.empty
              .requestConfirmation(
                category: AgentPermissionCategory.browserSubmit,
                capabilityName: 'submit',
                requestedAt: DateTime.utc(2020),
              )
              .toJson(),
        },
      );
      final other = await repository.createRun(query: 'other', title: 'other');
      final result = await reconcileHomeShellAgentRuns(
        repository: repository,
        isCurrent: () => true,
        reconcileCosts: () async {
          expect(
            (await repository.getRun(expired.id)).status,
            AgentRunStatus.queued,
          );
          return 1;
        },
      );
      expect(result, (costs: 1, interrupted: 1));
      expect(
        (await repository.getRun(expired.id)).status,
        AgentRunStatus.cancelled,
      );
      expect((await repository.getRun(other.id)).status, AgentRunStatus.failed);
      await db.close();
    },
  );

  test('dispatch releases ownership after an error', () async {
    final authority = HomeShellBackupDispatchAuthority();
    await expectLater(
      authority.run(() async => throw StateError('dispatch failed')),
      throwsStateError,
    );
    var calls = 0;
    await authority.run(() async {
      calls++;
    });
    expect(calls, 1);
  });

  test('local pending preflight does not need a network read', () async {
    var networkReads = 0;
    final result = await prepareHomeShellPendingBackup(
      settings: const ScheduledBackupSettings(
        enabled: true,
        targets: {BackupTarget.local},
      ),
      backupService: _MockBackupService(),
      readPendingBackup: () async => 'pending',
      readTransports: () async {
        networkReads++;
        return [ConnectivityResult.none];
      },
      isCurrent: () => true,
      publishConfirmedFailure: (_) async => throw StateError('unexpected'),
    );
    expect(result?.pendingTimestamp, 'pending');
    expect(result?.targets.backupToLocal, isTrue);
    expect(networkReads, 0);
  });

  test('fresh transport policy runs before selected target auth', () async {
    final service = _MockBackupService();
    final s3 = _MockS3BackupProvider();
    when(() => service.s3).thenReturn(s3);
    when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
    final events = <String>[];
    final result = await prepareHomeShellPendingBackup(
      settings: const ScheduledBackupSettings(
        enabled: true,
        targets: {BackupTarget.local, BackupTarget.s3},
      ),
      backupService: service,
      readPendingBackup: () async {
        events.add('marker');
        return 'pending';
      },
      readTransports: () async {
        events.add('network');
        return [ConnectivityResult.mobile];
      },
      isCurrent: () => true,
      publishConfirmedFailure: (_) async {
        events.add('failure');
        return true;
      },
    );
    expect(result, isNull);
    expect(events, ['marker', 'network']);
    verifyNever(() => s3.isAuthenticated());
  });

  test(
    'selected local cannot bypass unavailable remote and exact error',
    () async {
      final service = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => service.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
      BackupResult? failure;
      final result = await prepareHomeShellPendingBackup(
        settings: const ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.local, BackupTarget.s3},
        ),
        backupService: service,
        readPendingBackup: () async => 'pending',
        readTransports: () async => [ConnectivityResult.wifi],
        isCurrent: () => true,
        publishConfirmedFailure: (value) async {
          failure = value;
          return true;
        },
      );
      expect(result, isNull);
      expect(failure?.errorType, BackupErrorType.cloudAuthFailed);
      expect(failure?.error, 'A selected backup destination is unavailable');
    },
  );

  group('home-shell startup partition gate', () {
    test('switching and error invalidate hooks until one ready resume', () {
      final gate = HomeShellStartupGeneration();
      const guest = LocalDataIdentity.guest();
      final account = LocalDataIdentity.authenticated('account-a');

      expect(
        gate.observeBoundary(
          identity: guest,
          partition: LocalDataPartitionState.ready(guest),
          access: LocalDataPartitionAccess.ready,
        ),
        isFalse,
      );
      final guestGeneration = gate.claim(guest);
      expect(guestGeneration, isNotNull);
      expect(gate.claim(guest), isNull);

      expect(
        gate.observeBoundary(
          identity: guest,
          partition: LocalDataPartitionState.switching(
            activeIdentity: guest,
            targetIdentity: account,
          ),
          access: LocalDataPartitionAccess.switching,
        ),
        isTrue,
      );
      expect(gate.isCurrent(guestGeneration!, guest), isFalse);
      expect(gate.claim(guest), isNull);

      final invalidatedGeneration = gate.generation;
      expect(
        gate.observeBoundary(
          identity: guest,
          partition: LocalDataPartitionState.error(
            activeIdentity: guest,
            targetIdentity: account,
            errorCode: 'StateError',
          ),
          access: LocalDataPartitionAccess.error,
        ),
        isFalse,
      );
      expect(gate.generation, invalidatedGeneration);
      expect(gate.claim(account), isNull);

      // Even a nominally ready controller cannot resume against a mismatched
      // identity or while the independent access gate is closed.
      gate.observeBoundary(
        identity: account,
        partition: LocalDataPartitionState.ready(guest),
        access: LocalDataPartitionAccess.ready,
      );
      expect(gate.claim(account), isNull);

      gate.observeBoundary(
        identity: account,
        partition: LocalDataPartitionState.ready(account),
        access: LocalDataPartitionAccess.ready,
      );
      final accountGeneration = gate.claim(account);
      expect(accountGeneration, isNotNull);
      expect(accountGeneration, greaterThan(guestGeneration));
      expect(gate.claim(account), isNull);
      expect(gate.isCurrent(accountGeneration!, account), isTrue);
    });

    test('a guard read per tap follows an account cutover', () {
      final gate = HomeShellStartupGeneration();
      const guest = LocalDataIdentity.guest();
      final account = LocalDataIdentity.authenticated('account-a');
      var identity = guest;
      void ready() => gate.observeBoundary(
        identity: identity,
        partition: LocalDataPartitionState.ready(identity),
        access: LocalDataPartitionAccess.ready,
      );

      ready();
      final firstClaim = gate.claim(guest)!;
      // The two guards a tap listener that is subscribed once can hold.
      bool captured() => gate.isCurrent(firstClaim, guest);
      bool perTap() => gate.isCurrent(gate.generation, identity);
      expect(captured(), isTrue);
      expect(perTap(), isTrue);

      gate.observeBoundary(
        identity: guest,
        partition: LocalDataPartitionState.switching(
          activeIdentity: guest,
          targetIdentity: account,
        ),
        access: LocalDataPartitionAccess.switching,
      );
      expect(perTap(), isFalse, reason: 'no window restore mid-cutover');

      identity = account;
      ready();
      expect(gate.claim(account), isNotNull);
      expect(captured(), isFalse, reason: 'the first claim never returns');
      expect(perTap(), isTrue);
    });
  });

  test('desktop due requests share one in-flight dispatch', () async {
    final authority = HomeShellBackupDispatchAuthority();
    final release = Completer<void>();
    var dispatches = 0;

    Future<void> dispatch() => authority.run(() async {
      dispatches++;
      await release.future;
    });

    final first = dispatch();
    final second = dispatch();
    await Future<void>.delayed(Duration.zero);

    expect(dispatches, 1);
    release.complete();
    await Future.wait([first, second]);

    await dispatch();
    expect(dispatches, 2);
  });

  test(
    'unavailable selected remote target never falls back to local',
    () async {
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => backupService.s3).thenReturn(s3);
      when(() => s3.isAuthenticated()).thenAnswer((_) async => false);

      final targets = await resolveHomeShellScheduledBackupTargets(
        settings: const ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.s3},
        ),
        backupService: backupService,
      );

      expect(targets.canExecute, isFalse);
      expect(targets.backupToLocal, isFalse);
      expect(targets.remoteProviders, isEmpty);
      expect(targets.unavailableTargets, {BackupTarget.s3});
    },
  );

  group('home-shell pending backup preflight', () {
    test(
      'missing pending marker skips destination checks and failure status',
      () async {
        final backupService = _MockBackupService();
        final s3 = _MockS3BackupProvider();
        when(() => backupService.s3).thenReturn(s3);
        when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
        var failurePublications = 0;

        final preparation = await prepareHomeShellPendingBackup(
          settings: const ScheduledBackupSettings(
            enabled: true,
            targets: {BackupTarget.s3},
          ),
          backupService: backupService,
          readPendingBackup: () async => null,
          readTransports: () async => [ConnectivityResult.wifi],
          isCurrent: () => true,
          publishConfirmedFailure: (result) async {
            failurePublications++;
            return true;
          },
        );

        expect(preparation, isNull);
        verifyNever(() => s3.isAuthenticated());
        expect(failurePublications, 0);
      },
    );

    test(
      'real pending marker publishes unavailable destination failure',
      () async {
        final account = LocalDataIdentity.authenticated('account-a');
        const pendingTimestamp = '2026-09-08T12:00:00.000Z';
        const previousSuccess = '2026-09-01T08:00:00.000Z';
        SharedPreferences.setMockInitialValues({
          localDataPreferenceKey(account, 'pending_scheduled_backup'):
              pendingTimestamp,
          localDataPreferenceKey(account, 'last_backup_timestamp'):
              previousSuccess,
        });
        final preferences = await SharedPreferences.getInstance();
        final backupService = _MockBackupService();
        final s3 = _MockS3BackupProvider();
        when(() => backupService.s3).thenReturn(s3);
        when(() => s3.isAuthenticated()).thenAnswer((_) async => false);
        final events = <String>[];

        final preparation = await prepareHomeShellPendingBackup(
          settings: const ScheduledBackupSettings(
            enabled: true,
            targets: {BackupTarget.s3},
          ),
          backupService: backupService,
          readPendingBackup: () async {
            events.add('read_pending');
            return preferences.getString(
              localDataPreferenceKey(account, 'pending_scheduled_backup'),
            );
          },
          readTransports: () async => [ConnectivityResult.wifi],
          isCurrent: () => true,
          publishConfirmedFailure: (result) async {
            events.add('publish_failure');
            return updateLastBackupFailureInfo(account, result);
          },
        );

        expect(preparation, isNull);
        expect(events.first, 'read_pending');
        expect(events.last, 'publish_failure');
        expect(
          preferences.getString(
            localDataPreferenceKey(account, 'pending_scheduled_backup'),
          ),
          pendingTimestamp,
        );
        expect(
          preferences.getString(
            localDataPreferenceKey(account, 'last_backup_timestamp'),
          ),
          previousSuccess,
        );
        final failureInfo = LastBackupInfo.fromJson(
          jsonDecode(
                preferences.getString(
                  localDataPreferenceKey(account, 'last_backup_info'),
                )!,
              )
              as Map<String, dynamic>,
        );
        expect(failureInfo.wasSuccessful, isFalse);
      },
    );

    test(
      'authentication exception publishes failure and preserves pending marker',
      () async {
        final account = LocalDataIdentity.authenticated('account-a');
        const pendingTimestamp = '2026-09-08T12:00:00.000Z';
        SharedPreferences.setMockInitialValues({
          localDataPreferenceKey(account, 'pending_scheduled_backup'):
              pendingTimestamp,
        });
        final preferences = await SharedPreferences.getInstance();
        final backupService = _MockBackupService();
        final s3 = _MockS3BackupProvider();
        when(() => backupService.s3).thenReturn(s3);
        when(
          () => s3.isAuthenticated(),
        ).thenThrow(StateError('authentication check failed'));

        final preparation = await prepareHomeShellPendingBackup(
          settings: const ScheduledBackupSettings(
            enabled: true,
            targets: {BackupTarget.s3},
          ),
          backupService: backupService,
          readPendingBackup: () async => preferences.getString(
            localDataPreferenceKey(account, 'pending_scheduled_backup'),
          ),
          readTransports: () async => [ConnectivityResult.wifi],
          isCurrent: () => true,
          publishConfirmedFailure: (result) =>
              updateLastBackupFailureInfo(account, result),
        );

        expect(preparation, isNull);
        expect(
          preferences.getString(
            localDataPreferenceKey(account, 'pending_scheduled_backup'),
          ),
          pendingTimestamp,
        );
        final failureInfo = LastBackupInfo.fromJson(
          jsonDecode(
                preferences.getString(
                  localDataPreferenceKey(account, 'last_backup_info'),
                )!,
              )
              as Map<String, dynamic>,
        );
        expect(failureInfo.wasSuccessful, isFalse);
      },
    );

    test('account switch blocks delayed pre-upload failure status', () async {
      final backupService = _MockBackupService();
      final s3 = _MockS3BackupProvider();
      when(() => backupService.s3).thenReturn(s3);
      var isCurrent = true;
      when(() => s3.isAuthenticated()).thenAnswer((_) async {
        isCurrent = false;
        throw StateError('old account authentication check failed');
      });
      var failurePublications = 0;

      final preparation = await prepareHomeShellPendingBackup(
        settings: const ScheduledBackupSettings(
          enabled: true,
          targets: {BackupTarget.s3},
        ),
        backupService: backupService,
        readPendingBackup: () async => 'persisted-intent',
        readTransports: () async => [ConnectivityResult.wifi],
        isCurrent: () => isCurrent,
        publishConfirmedFailure: (result) async {
          failurePublications++;
          return true;
        },
      );

      expect(preparation, isNull);
      expect(failurePublications, 0);
    });
  });

  group('persisted pending remote backup transport gate', () {
    test(
      'retains intent before and after an allowed transport check',
      () async {
        const gate = PendingRemoteBackupIntentGate();
        String? pendingMarker = 'persisted-intent';
        var readCalls = 0;

        Future<String?> read() async {
          readCalls++;
          return pendingMarker;
        }

        Future<String?> attempt(List<ConnectivityResult> transports) {
          return gate.readWhenAllowed(
            hasRemoteTarget: true,
            wifiOnly: true,
            readTransports: () async => transports,
            isCurrent: () => true,
            read: read,
          );
        }

        expect(await attempt([ConnectivityResult.mobile]), isNull);
        expect(await attempt([ConnectivityResult.none]), isNull);
        expect(pendingMarker, 'persisted-intent');
        expect(readCalls, 0);

        expect(await attempt([ConnectivityResult.wifi]), 'persisted-intent');
        expect(pendingMarker, 'persisted-intent');
        expect(readCalls, 1);
      },
    );

    test(
      'does not read after partition becomes stale during re-check',
      () async {
        const gate = PendingRemoteBackupIntentGate();
        var isCurrent = true;
        var read = false;

        final marker = await gate.readWhenAllowed(
          hasRemoteTarget: true,
          wifiOnly: false,
          readTransports: () async {
            isCurrent = false;
            return [ConnectivityResult.wifi];
          },
          isCurrent: () => isCurrent,
          read: () async {
            read = true;
            return 'persisted-intent';
          },
        );

        expect(marker, isNull);
        expect(read, isFalse);
      },
    );
  });

  group('home-shell lifecycle callback teardown', () {
    late List<String> logLines;
    late DebugPrintCallback originalDebugPrint;

    // A trace is below the persisted level, so observe the console line.
    setUp(() {
      logLines = [];
      originalDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {
        if (message != null) logLines.add(message);
      };
    });

    tearDown(() => debugPrint = originalDebugPrint);

    test('clears both registered callbacks when the service is live', () {
      final lifecycle = _MockAppLifecycleService();
      Future<void> pause() async {}
      Future<void> resume() async {}

      detachHomeShellLifecycleCallbacks(
        readLifecycle: () => lifecycle,
        pauseCallback: pause,
        resumeCallback: resume,
      );

      verify(() => lifecycle.clearOnPauseCallback(pause)).called(1);
      verify(() => lifecycle.clearOnResumeCallback(resume)).called(1);
      expect(
        logLines.where((l) => l.contains('lifecycle_callback_cleanup')),
        isEmpty,
      );
    });

    test('a torn-down container is traced instead of silently dropped', () {
      Future<void> pause() async {}

      expect(
        () => detachHomeShellLifecycleCallbacks(
          readLifecycle: () => throw StateError('container disposed'),
          pauseCallback: pause,
          resumeCallback: null,
        ),
        returnsNormally,
      );

      final traced = logLines
          .where(
            (l) => l.contains('performance.lifecycle_callback_cleanup.trace'),
          )
          .toList();
      expect(traced, hasLength(1));
      expect(traced.single, contains('operation=home_shell_dispose'));
      expect(traced.single, contains('errorType=StateError'));
      expect(traced.single, isNot(contains('container disposed')));
    });
  });

  group('Hermes relay resume sync', () {
    late List<({String event, Map<String, Object?>? data})> events;
    setUp(() {
      events = [];
      AppLogger.instance.installBreadcrumbSink((
        eventName, {
        category,
        type,
        data,
      }) {
        if (eventName.startsWith('sync.scheduler_lifecycle.')) {
          events.add((event: eventName, data: data));
        }
      });
    });
    tearDown(AppLogger.instance.clearBreadcrumbSink);

    Future<int> resume(Object error, {bool active = true}) async {
      var invalidations = 0;
      await synchronizeHermesRelayOnResume(
        synchronize: () async => throw error,
        sessionActive: () => active,
        isCurrent: () => true,
        invalidateSession: () => invalidations++,
      );
      return invalidations;
    }

    test(
      'a relay failure on a live session keeps it for the backoff to retry',
      () async {
        final invalidations = await resume(
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 429,
          ),
        );
        expect(invalidations, 0);
        expect(events.map((e) => e.event), [
          LogEvents.syncSchedulerLifecycleDegraded.id,
        ]);
        expect(events.single.data?['failureClass'], 'throttled');
      },
    );

    test('a session that shut itself down is replaced', () async {
      expect(await resume(StateError('inactive'), active: false), 1);
      expect(events.map((e) => e.event), [
        LogEvents.syncSchedulerLifecycleFailed.id,
      ]);
      expect(events.single.data?['errorRuntimeType'], 'StateError');
    });

    final databaseClosed = StateError(
      "Can't re-open a database after closing it. Please create a new "
      'database connection and open that instead.',
    );

    test(
      'a closed database on a stopped session is a replaced warning',
      () async {
        expect(await resume(databaseClosed, active: false), 1);
        expect(events.map((e) => e.event), [
          LogEvents.syncSchedulerLifecycleDegraded.id,
        ]);
        final data = events.single.data!;
        expect(data['operation'], 'hermes_relay_resume');
        expect(data['entityKind'], 'hermes_relay_session');
        expect(data['reason'], 'database_closed');
        expect(data['errorCode'], 'sync_database_closed');
        expect(data['errorRuntimeType'], 'StateError');
      },
    );

    test('a database lookalike on a stopped session stays a failure', () async {
      expect(
        await resume(
          StateError('database closed PRIVATE_SENTINEL_2105'),
          active: false,
        ),
        1,
      );
      expect(events.map((e) => e.event), [
        LogEvents.syncSchedulerLifecycleFailed.id,
      ]);
      final data = events.single.data!;
      expect(data['errorRuntimeType'], 'StateError');
      expect(data, isNot(contains('reason')));
      expect(data, isNot(contains('errorCode')));
      expect(
        data.values.map((v) => '$v'),
        everyElement(isNot(contains('PRIVATE_SENTINEL_2105'))),
      );
    });

    test('a closed-database message never exports its private tail', () async {
      expect(
        await resume(
          StateError(
            'This database or transaction runner has already been closed '
            'and may not be used\nanymore. PRIVATE_SENTINEL_2105',
          ),
          active: false,
        ),
        1,
      );
      expect(events.map((e) => e.event), [
        LogEvents.syncSchedulerLifecycleDegraded.id,
      ]);
      final data = events.single.data!;
      expect(data['reason'], 'database_closed');
      expect(
        data.values.map((v) => '$v'),
        everyElement(isNot(contains('PRIVATE_SENTINEL_2105'))),
      );
    });

    for (final active in [false, true]) {
      test(
        'an identity change is replaced even before cleanup (active: $active)',
        () async {
          expect(
            await resume(
              const SyncOwnershipException(
                SyncOwnershipFailure.identityMismatch,
              ),
              active: active,
            ),
            1,
          );
          expect(events.map((e) => e.event), [
            LogEvents.syncSchedulerLifecycleFailed.id,
          ]);
          expect(events.single.data?['errorRuntimeType'], 'ApplicationError');
        },
      );
    }

    test('a closed database on a live session keeps it', () async {
      expect(await resume(databaseClosed), 0);
      expect(events.map((e) => e.event), [
        LogEvents.syncSchedulerLifecycleDegraded.id,
      ]);
      final data = events.single.data!;
      expect(data, contains('failureClass'));
      expect(data, isNot(contains('reason')));
    });

    test('a stale closed-database pass does nothing', () async {
      var invalidations = 0;
      await synchronizeHermesRelayOnResume(
        synchronize: () async => throw databaseClosed,
        sessionActive: () => false,
        isCurrent: () => false,
        invalidateSession: () => invalidations++,
      );
      expect(invalidations, 0);
      expect(events, isEmpty);
    });

    test('a stale startup generation does nothing', () async {
      var invalidations = 0;
      await synchronizeHermesRelayOnResume(
        synchronize: () async => throw StateError('inactive'),
        sessionActive: () => false,
        isCurrent: () => false,
        invalidateSession: () => invalidations++,
      );
      expect(invalidations, 0);
      expect(events, isEmpty);
    });
  });

  group('runtime services startup ordering', () {
    Future<List<String>> start(
      Future<void> Function() migrate, {
      Duration budget = const Duration(seconds: 5),
      bool Function()? isCurrent,
    }) async {
      final calls = <String>[];
      await startHomeShellRuntimeServices(
        refreshModels: () async {},
        initializeBudget: () async {},
        migrate: () async {
          calls.add('migrate');
          await migrate();
        },
        isCurrent: isCurrent ?? () => true,
        startSync: () async => calls.add('sync'),
        startBackground: () async => calls.add('background'),
        migrationBudget: budget,
      );
      return calls;
    }

    test('migrations run first, then sync and background work', () async {
      expect(await start(() async {}), ['migrate', 'sync', 'background']);
    });

    test('a throwing migration still starts sync and background', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(await start(() async => throw StateError('legacy step')), [
        'migrate',
        'sync',
        'background',
      ]);
      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.agentRuntimeLegacyMigrationFailed.id),
        ),
        hasLength(1),
      );
    });

    test('a migration that outlives its budget does not hold sync', () async {
      final never = Completer<void>();
      expect(
        await start(
          () => never.future,
          budget: const Duration(milliseconds: 10),
        ),
        ['migrate', 'sync', 'background'],
      );
    });

    test('returning to the same account retires the earlier wait', () async {
      final gate = HomeShellStartupGeneration();
      final account = LocalDataIdentity.authenticated('a');
      int claim(LocalDataIdentity identity) {
        gate.observeBoundary(
          identity: identity,
          partition: LocalDataPartitionState.ready(identity),
          access: LocalDataPartitionAccess.ready,
        );
        return gate.claim(identity)!;
      }

      final first = claim(account);
      final budget = Completer<void>();
      final calls = <String>[];
      final pending = startHomeShellRuntimeServices(
        refreshModels: () async {},
        initializeBudget: () => budget.future,
        migrate: () async => calls.add('migrate'),
        isCurrent: () => gate.isCurrent(first, account),
        startSync: () async => calls.add('sync'),
        startBackground: () async => calls.add('background'),
      );
      claim(const LocalDataIdentity.guest());
      final latest = claim(account);
      expect(gate.claim(account), isNull);
      budget.complete();
      await pending;
      expect(calls, isEmpty);
      expect(
        await start(
          () async {},
          isCurrent: () => gate.isCurrent(latest, account),
        ),
        ['migrate', 'sync', 'background'],
      );
    });

    test('a change during migration cancels the old startup', () async {
      var current = true;
      expect(
        await start(() async {
          current = false;
        }, isCurrent: () => current),
        ['migrate'],
      );
    });

    testWidgets('stalled models and budget share a deadline and start once', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final models = Completer<void>();
      final budget = Completer<void>();
      final calls = <String>[];
      final startup = startHomeShellRuntimeServices(
        refreshModels: () => models.future,
        initializeBudget: () => budget.future,
        migrate: () async => calls.add('migrate'),
        isCurrent: () => true,
        startSync: () async => calls.add('sync'),
        startBackground: () async => calls.add('background'),
      );
      await tester.pump(const Duration(milliseconds: 2999));
      expect(calls, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(calls, ['migrate', 'sync', 'background']);
      await startup;
      for (final entity in ['model_catalog', 'budget']) {
        expect(
          logs,
          contains(
            allOf(
              contains('event=performance.bounded_operation.timed_out'),
              contains('entityKind=$entity'),
            ),
          ),
        );
      }
      models.complete();
      budget.complete();
      await tester.pump();
      expect(calls, ['migrate', 'sync', 'background']);
    });

    test('warmup failures are reported and allow startup', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final calls = <String>[];
      await startHomeShellRuntimeServices(
        refreshModels: () => throw StateError('models'),
        initializeBudget: () async => throw StateError('budget'),
        migrate: () async => calls.add('migrate'),
        isCurrent: () => true,
        startSync: () async => calls.add('sync'),
        startBackground: () async => calls.add('background'),
      );
      expect(calls, ['migrate', 'sync', 'background']);
      expect(logs, contains(contains('event=model.catalog_refresh.failed')));
      expect(
        logs,
        contains(contains('event=settings.budget_initialization.failed')),
      );
    });
  });
}
