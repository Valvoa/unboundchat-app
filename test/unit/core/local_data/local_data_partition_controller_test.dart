// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_profile_gate.dart';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_browser_session.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import '../../../helpers/service_failure_logs.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/database_encryption.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/local_data/startup_recovery_controller.dart';

final class _StableCodeError with LoggableError implements Exception {
  @override
  String get errorCode => AppErrorCode.remoteAccountDeletionPending;
}

final class _MemoryIdentityPersistence implements LocalDataIdentityPersistence {
  _MemoryIdentityPersistence({this.events});

  final List<String>? events;
  LocalDataIdentity value = const LocalDataIdentity.guest();
  final writes = <LocalDataIdentity>[];

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async {
    events?.add('publish:${identity.safeLabel}');
    writes.add(identity);
    value = identity;
  }
}

final class _MemorySyncConfirmationPersistence
    implements LocalDataSyncConfirmationPersistence {
  final requiredIdentities = <LocalDataIdentity>{};

  @override
  Future<void> clear(LocalDataIdentity identity) async {
    requiredIdentities.remove(identity);
  }

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async {
    return requiredIdentities.contains(identity);
  }

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {
    requiredIdentities.add(identity);
  }
}

/// The production intent record, written raw as only an outside writer could.
const _intentKey = 'unboundchat.pending_local_account_erasure_user_id_v1';

String _encodeIntent(LocalDataAccountErasureIntent intent) => jsonEncode({
  'version': 1,
  'user_id': intent.identity.userId,
  'capability': intent.capability,
});

/// In-memory plugin storage under the production intent store. It counts
/// intent reads and can refuse them.
final class _IntentStorage extends TestFlutterSecureStoragePlatform {
  _IntentStorage({this.refuseIntentReads = false}) : super({});

  final bool refuseIntentReads;
  int intentReads = 0;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) {
    if (key == _intentKey) {
      intentReads++;
      if (refuseIntentReads) throw StateError('intent store must stay unread');
    }
    return super.read(key: key, options: options);
  }
}

final class _FakePartitionHooks implements LocalDataPartitionHooks {
  _FakePartitionHooks({List<String>? events}) : events = events ?? <String>[];

  final List<String> events;
  Completer<void>? firstChatGate;
  Completer<void>? backupGate;
  Completer<void>? eraseGate;
  bool failEraseActive = false;
  bool failEraseClosed = false;
  bool failClose = false;
  String? failQuiescence;
  Completer<void>? closeGate;
  Object? closeError;
  int rebuildFailuresRemaining = 0;
  void Function(LocalDataIdentity targetIdentity)? onRebuild;

  @override
  Future<void> cancelChatStreamingIfActive() async {
    events.add('chat');
    if (failQuiescence == 'chat') {
      throw StateError('injected teardown failure');
    }
    final gate = firstChatGate;
    firstChatGate = null;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> cancelAgentRunsIfActive() async {
    events.add('agent');
    if (failQuiescence == 'agent') {
      throw StateError('injected teardown failure');
    }
  }

  @override
  Future<void> quiesceBackupsIfActive() async {
    events.add('backup');
    if (failQuiescence == 'backup') {
      throw StateError('injected teardown failure');
    }
    final gate = backupGate;
    backupGate = null;
    if (gate != null) await gate.future;
  }

  @override
  Future<void> quiesceSyncIfActive() async {
    events.add('sync');
    if (failQuiescence == 'sync') {
      throw StateError('injected teardown failure');
    }
  }

  @override
  Future<void> closeDatabaseIfActive() async {
    events.add('close');
    await closeGate?.future;
    if (closeError case final error?) throw error;
    if (failClose) throw StateError('raw-user-id-must-not-surface');
  }

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {
    events.add('erase-active:${identity.safeLabel}');
    await eraseGate?.future;
    if (failEraseActive) {
      throw StateError('raw-user-id-must-not-surface');
    }
  }

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {
    events.add('erase-closed:${identity.safeLabel}');
    if (failEraseClosed) {
      throw StateError('raw-user-id-must-not-surface');
    }
  }

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    events.add('rebuild:${targetIdentity.safeLabel}');
    onRebuild?.call(targetIdentity);
    if (rebuildFailuresRemaining > 0) {
      rebuildFailuresRemaining--;
      throw StateError('raw-user-id-must-not-surface');
    }
  }
}

Future<void> _createEmptyDatabase(File file, {int? marker}) async {
  await file.parent.create(recursive: true);
  final database = AppDatabase.forTesting(NativeDatabase(file));
  await database.customSelect('SELECT 1').getSingle();
  if (marker != null) {
    await database.customStatement('PRAGMA application_id = $marker');
  }
  await database.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final engine in BrowserEraseEngine.values) {
    for (final (failure, cause) in <(Object, String)>[
      (const BrowserSessionException.timedOut(), 'timeout'),
      (
        const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser_engine_unavailable',
        ),
        'engine_unavailable',
      ),
      (
        const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser-session-private-path',
        ),
        'engine_error',
      ),
      (
        StateError('https://private-host.example/cookie/private-path'),
        'unknown',
      ),
    ]) {
      test(
        'erase diagnostics classify $cause on ${engine.name} without browser content',
        () async {
          final logs = captureServiceFailureLogs();
          final gate = AgentBrowserProfileGate(
            erase: () async => throw failure,
            engine: () => engine,
          );
          await gate.depart(trigger: BrowserEraseTrigger.accountDeletion);
          final eventLines = logs
              .where((line) => line.contains('event=agent.browser_erase'))
              .toList();
          final engineName = switch (engine) {
            BrowserEraseEngine.inAppWebview => 'in_app_webview',
            BrowserEraseEngine.playwright => 'playwright',
            BrowserEraseEngine.none => 'none',
          };
          final outcome = cause == 'timeout' ? 'timed_out' : 'failed';
          expect(
            eventLines,
            contains(
              allOf(
                contains('event=agent.browser_erase.$outcome'),
                contains('causeClass=$cause'),
                contains('engine=$engineName'),
              ),
            ),
          );
          expect(eventLines, contains(contains('trigger=account_deletion')));
          for (final line in eventLines) {
            expect(
              line,
              isNot(
                anyOf(
                  contains('https://'),
                  contains('private-host.example'),
                  contains('cookie'),
                  contains('private-path'),
                ),
              ),
            );
          }
        },
      );
    }
  }

  // Decisions 51.3/16:40 extend 737f1f799f: durable erasure intent must
  // precede identity publication, including when cutover never commits.
  for (final afterMarker in [false, true]) {
    test(
      'failure ${afterMarker ? "after" : "before"} marker write preserves identity and restart privacy',
      () async {
        final logs = captureServiceFailureLogs();
        final persistence = _MemoryIdentityPersistence();
        final hooks = _FakePartitionHooks()..failClose = afterMarker;
        final engine = RecordingBrowserProfileEngine()
          ..erasureError = StateError('https://private.example/cookie/path');
        final container = ProviderContainer(
          overrides: [
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
            agentBrowserProfileGateProvider.overrideWithValue(
              AgentBrowserProfileGate(
                erase: engine.forgetAllData,
                preferences: afterMarker
                    ? SharedPreferences.getInstance
                    : () async => throw StateError('marker-write-refused'),
                clock: () => DateTime.utc(2026),
              ),
            ),
          ],
        );
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .switchTo(LocalDataIdentity.authenticated('next'));
        expect(result.isReady, isFalse);
        expect(
          container.read(localDataIdentityProvider),
          const LocalDataIdentity.guest(),
        );
        expect(persistence.writes, isEmpty);
        container.dispose();
        final preferences = await SharedPreferences.getInstance();
        expect(
          preferences.containsKey(AgentBrowserProfileGate.pendingKey),
          afterMarker,
        );
        if (afterMarker) {
          final restarted = AgentBrowserProfileGate(
            erase: engine.forgetAllData,
            clock: () => DateTime.utc(2026).add(const Duration(hours: 2)),
          );
          await expectLater(
            restarted.requireReady(),
            throwsA(isA<BrowserSessionException>()),
          );
          expect(restarted.isReady, isFalse);
          engine.erasureError = null;
          await restarted.requireReady();
          expect(restarted.isReady, isTrue);
          expect(
            logs,
            contains(
              allOf(
                contains('event=agent.browser_erase_pending.observed'),
                contains('trigger=restart_pending'),
              ),
            ),
          );
          expect(
            logs,
            contains(
              allOf(
                contains('event=agent.browser_erase_cleared.ok'),
                contains('attemptCount=3'),
                contains('ageBucket=under_day'),
              ),
            ),
          );
          expect(
            logs,
            contains(
              allOf(
                contains('event=agent.browser_erase.failed'),
                contains('causeClass=unknown'),
                contains('engine=none'),
              ),
            ),
          );
          for (final line in logs.where(
            (line) => line.contains('event=agent.browser_erase'),
          )) {
            expect(
              line,
              isNot(
                anyOf(
                  contains('https://'),
                  contains('private.example'),
                  contains('cookie'),
                  contains('/path'),
                ),
              ),
            );
          }
        }
      },
    );
  }

  test(
    'admission close hooks start before return and close is shared',
    () async {
      const identity = LocalDataIdentity.guest();
      final barrier = LocalDataWorkAdmissionBarrier(identity);
      final gate = Completer<void>();
      final registration = barrier.acquire(identity);
      var started = false;
      barrier.addCloseHook(() {
        started = true;
        return gate.future;
      });

      final closing = barrier.closeAndWait();
      expect(started, isTrue);
      expect(identical(closing, barrier.closeAndWait()), isTrue);
      expect(
        () => barrier.open(identity),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      gate.complete();
      await gate.future;
      expect(
        () => barrier.open(identity),
        throwsA(isA<LocalDataWorkAdmissionCloseException>()),
      );
      registration.release();
      await closing;
      barrier.open(identity);
      barrier.acquire(identity).release();
    },
  );

  test('failed admission close hook keeps reopen blocked', () async {
    const identity = LocalDataIdentity.guest();
    final barrier = LocalDataWorkAdmissionBarrier(identity);
    barrier.addCloseHook(() async => throw StateError('close failed'));

    final closing = barrier.closeAndWait();
    await expectLater(
      closing,
      throwsA(isA<LocalDataWorkAdmissionCloseException>()),
    );
    expect(identical(closing, barrier.closeAndWait()), isTrue);
    expect(
      () => barrier.open(identity),
      throwsA(isA<LocalDataWorkAdmissionCloseException>()),
    );
  });

  test('partition Retry keeps a mixed close failure cached', () async {
    final hooks = _FakePartitionHooks();
    final container = ProviderContainer(
      overrides: [localDataPartitionHooksProvider.overrideWithValue(hooks)],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );
    final barrier = container.read(localDataWorkAdmissionBarrierProvider);
    final sqlRefusal = StateError('synthetic SQL refusal');
    var chatCloses = 0;
    var otherCloses = 0;
    barrier.addCloseHook(() async {
      chatCloses++;
      throw sqlRefusal;
    }, canRetry: (error) => identical(error, sqlRefusal));
    barrier.addCloseHook(() async {
      otherCloses++;
      throw StateError('synthetic unrelated refusal');
    });

    final initial = await controller.switchTo(
      LocalDataIdentity.authenticated('incoming'),
    );
    final closing = barrier.closeAndWait();
    expect(initial.errorCode, AppErrorCode.localDataWorkAdmissionCloseBlocked);
    expect(await controller.retryFailedOperation(), isTrue);
    expect(
      container.read(localDataPartitionControllerProvider).errorCode,
      initial.errorCode,
    );
    expect(barrier.closeAndWait(), same(closing));
    expect(chatCloses, 1);
    expect(otherCloses, 1);
    expect(hooks.events, isEmpty);
  });

  for (final supersede in [false, true]) {
    testWidgets(
      supersede
          ? 'queued partition Retry cannot depart the successor after late SQL settlement'
          : 'partition close recovery shares its deadline and retains late settlement',
      (tester) async {
        const guest = LocalDataIdentity.guest();
        final account = LocalDataIdentity.authenticated('outgoing');
        final logs = captureServiceFailureLogs();
        final hooks = _FakePartitionHooks();
        final persistence = _MemoryIdentityPersistence()..value = account;
        final container = ProviderContainer(
          overrides: [
            agentBrowserIdentityDepartureErasureProvider.overrideWithValue(
              (_, _, _) async {},
            ),
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(account);
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        final generation = barrier.captureGeneration(account);
        final refusal = StateError('synthetic SQL refusal');
        final settlement = Completer<void>();
        var attempts = 0;
        barrier.addCloseHook(() async {
          if (++attempts == 1) throw refusal;
          await settlement.future;
        }, canRetry: (error) => identical(error, refusal));
        var unrelatedCloses = 0;
        barrier.addCloseHook(() async {
          unrelatedCloses++;
        });

        final initial = await controller.switchTo(guest);
        expect(
          initial.errorCode,
          AppErrorCode.localDataWorkAdmissionCloseBlocked,
        );
        final closedGeneration = barrier.graphGeneration;
        var retryFinished = false;
        final retry = controller.retryFailedOperation().then((retried) {
          retryFinished = true;
          return retried;
        });
        await tester.pump();
        expect(attempts, 2);
        expect(await controller.retryFailedOperation(), isFalse);

        await tester.pump(const Duration(milliseconds: 1000));
        LocalDataPartitionState? queuedOutcome;
        final queued = controller.switchTo(guest).then((outcome) {
          queuedOutcome = outcome;
        });
        await tester.pump(const Duration(milliseconds: 999));
        expect(retryFinished, isFalse);
        expect(queuedOutcome, isNull);
        expect(hooks.events, isEmpty);

        await tester.pump(const Duration(milliseconds: 1));
        expect(retryFinished, isTrue);
        expect(await retry, isTrue);
        expect(queuedOutcome?.errorCode, initial.errorCode);
        await queued;
        expect(await controller.retryFailedOperation(), isTrue);
        expect(
          container.read(localDataPartitionControllerProvider).errorCode,
          initial.errorCode,
        );
        expect(attempts, 2);
        expect(unrelatedCloses, 1);
        expect(hooks.events, isEmpty);
        expect(persistence.writes, isEmpty);
        expect(barrier.graphGeneration, closedGeneration);
        expect(barrier.isClosedGeneration(closedGeneration), isFalse);
        expect(
          () => barrier.open(account),
          throwsA(isA<LocalDataWorkAdmissionCloseException>()),
        );
        expect(
          logs.where(
            (line) =>
                line.contains(
                  'event=performance.bounded_operation.timed_out',
                ) &&
                line.contains('operation=local_data_admission_recovery'),
          ),
          hasLength(1),
        );

        settlement.complete();
        await tester.pump();
        expect(barrier.isClosedGeneration(closedGeneration), isTrue);
        expect(barrier.isCurrentGeneration(account, generation), isFalse);
        expect(container.read(localDataIdentityProvider), account);
        expect(hooks.events, isEmpty);
        expect(persistence.writes, isEmpty);

        if (supersede) {
          final next = LocalDataIdentity.authenticated('incoming');
          final switching = controller.switchTo(next);
          final staleRetry = controller.retryFailedOperation();
          expect((await switching).isReady, isTrue);
          await staleRetry;
          expect(container.read(localDataIdentityProvider), next);
          expect(persistence.writes, [next]);
        } else {
          expect(await controller.retryFailedOperation(), isTrue);
          expect(container.read(localDataIdentityProvider), guest);
        }
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isTrue,
        );
        expect(hooks.events.where((event) => event == 'close'), hasLength(1));
        expect(attempts, 2);
        expect(barrier.isCurrentGeneration(account, generation), isFalse);
      },
    );
  }
  testWidgets(
    'startup deadline and pause retain lock through late local erasure',
    (tester) async {
      final hooks = _FakePartitionHooks()..eraseGate = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      final account = LocalDataIdentity.authenticated('late-erase');
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var calls = 0;
      final owner = StartupRecoveryController(
        deadline: const Duration(seconds: 1),
        attempt: (attempt) async {
          calls++;
          final result = await controller.deleteActiveAccountAndSwitchToGuest(
            expectedIdentity: account,
            isCurrent: attempt.isCurrent,
            deleteRemoteAccount: () async {},
            clearAuthStorage: () async {},
            finalizeDeletion: () async {},
          );
          return StartupRecoveryResult(
            result.isReady
                ? StartupRecoveryStatus.ready
                : StartupRecoveryStatus.unresolved,
          );
        },
      );
      unawaited(owner.retry());
      await tester.pump();
      await tester.pump(const Duration(seconds: 2));
      expect(owner.state.status, StartupRecoveryStatus.unresolved);
      owner.pause();
      expect(owner.state.status, StartupRecoveryStatus.paused);
      unawaited(owner.retry());
      expect(calls, 1);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isFalse,
      );
      expect(
        () => container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(account),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );
      var queuedSwitchFinished = false;
      unawaited(
        controller
            .switchTo(const LocalDataIdentity.guest())
            .then((_) => queuedSwitchFinished = true),
      );
      await tester.pump();
      expect(queuedSwitchFinished, isFalse);
      hooks.eraseGate!.complete();
      await tester.pump();
      expect(owner.isReady, isTrue);
      expect(queuedSwitchFinished, isTrue);
      expect(
        container
            .read(localDataPartitionControllerProvider)
            .activeIdentity
            .isGuest,
        isTrue,
      );
      expect(
        hooks.events.where((e) => e.startsWith('erase-active:')),
        hasLength(1),
      );
      owner.dispose();
      container.dispose();
    },
  );

  testWidgets('retired startup cutover never erases a superseded identity', (
    tester,
  ) async {
    final hooks = _FakePartitionHooks();
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          _MemoryIdentityPersistence(),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _MemorySyncConfirmationPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    final account = LocalDataIdentity.authenticated('retired');
    container.read(localDataIdentityProvider.notifier).setForTesting(account);
    final remote = Completer<void>();
    final owner = StartupRecoveryController(
      attempt: (attempt) async {
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .deleteActiveAccountAndSwitchToGuest(
              expectedIdentity: account,
              isCurrent: attempt.isCurrent,
              deleteRemoteAccount: () => remote.future,
              clearAuthStorage: () async {},
              finalizeDeletion: () async {},
            );
        return StartupRecoveryResult(
          result.isReady
              ? StartupRecoveryStatus.ready
              : StartupRecoveryStatus.unresolved,
        );
      },
    );
    unawaited(owner.retry());
    await tester.pump();
    owner.invalidate();
    container.dispose();
    remote.complete();
    await tester.pump();
    expect(hooks.events.any((e) => e.startsWith('erase-')), isFalse);
    expect(owner.isReady, isFalse);
    owner.dispose();
  });

  test(
    'verified startup selection releases retired deletion auth ownership',
    () async {
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(
            _FakePartitionHooks(),
          ),
        ],
      );
      final account = LocalDataIdentity.authenticated('A');
      await container
          .read(localDataIdentityProvider.notifier)
          .activate(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var current = true;
      final deletion = controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        isCurrent: () => current,
        deleteRemoteAccount: () async {},
        clearAuthStorage: () async {},
        // The durable intent can finish clearing just as auth changes. The old
        // completion must stop, and verified startup must own later auth events.
        finalizeDeletion: () async {
          current = false;
        },
      );
      await Future<void>.delayed(Duration.zero);
      expect((await deletion).isReady, isFalse);
      final replacement = LocalDataIdentity.authenticated('B');
      final selection = controller.finishStartupRecovery(
        replacement,
        isCurrent: () => true,
      );
      await Future<void>.delayed(Duration.zero);
      expect((await selection).activeIdentity, replacement);
      final changes = StreamController<String?>();
      controller.observeAuthenticatedUserIds(changes.stream);
      changes.add('C');
      await Future<void>.delayed(Duration.zero);
      final active = container
          .read(localDataPartitionControllerProvider)
          .activeIdentity;
      container.dispose();
      final closed = changes.close();
      await Future<void>.delayed(Duration.zero);
      await closed;
      expect(active, LocalDataIdentity.authenticated('C'));
    },
  );

  testWidgets('retired startup selection never publishes its target', (
    tester,
  ) async {
    final persistence = _MemoryIdentityPersistence();
    final gate = Completer<void>();
    final hooks = _FakePartitionHooks()..firstChatGate = gate;
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _MemorySyncConfirmationPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );
    var current = true;
    final oldTarget = LocalDataIdentity.authenticated('old');
    final newTarget = LocalDataIdentity.authenticated('new');
    final old = controller.switchTo(oldTarget, isCurrent: () => current);
    await tester.pump();
    current = false;
    final next = controller.switchTo(newTarget);
    gate.complete();
    await tester.pump();
    expect((await old).isReady, isFalse);
    expect((await next).activeIdentity, newTarget);
    expect(persistence.writes, [newTarget]);
    expect(hooks.events, isNot(contains('rebuild:${oldTarget.safeLabel}')));
    container.dispose();
  });

  test(
    'retired fenced switch publishes the active identity with a retry',
    () async {
      final gate = Completer<void>();
      final hooks = _FakePartitionHooks()..firstChatGate = gate;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final account = LocalDataIdentity.authenticated('A');
      await container
          .read(localDataIdentityProvider.notifier)
          .activate(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var current = true;
      final retired = controller.switchTo(
        const LocalDataIdentity.guest(),
        isCurrent: () => current,
      );
      await pumpEventQueue();
      expect(
        container.read(localDataPartitionControllerProvider).status,
        LocalDataPartitionStatus.switching,
      );
      // A cancelled sign-in retires its cutover with no queued successor.
      current = false;
      gate.complete();
      expect((await retired).isReady, isFalse);
      final published = container.read(localDataPartitionControllerProvider);
      expect(published.status, LocalDataPartitionStatus.error);
      expect(published.activeIdentity, account);
      expect(published.targetIdentity, account);
      expect(published.errorCode, AppErrorCode.localDataWorkAdmissionBlocked);
      expect(hooks.events, ['chat']);
      expect(await controller.retryFailedOperation(), isTrue);
      final repaired = container.read(localDataPartitionControllerProvider);
      expect(repaired.isReady, isTrue);
      expect(repaired.activeIdentity, account);
      expect(hooks.events.last, 'rebuild:${account.safeLabel}');
      container
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(account)
          .release();
    },
  );

  test(
    'retired switch that persisted its target retries where it started',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final hooks = _FakePartitionHooks();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final account = LocalDataIdentity.authenticated('A');
      final stale = LocalDataIdentity.authenticated('B');
      await container
          .read(localDataIdentityProvider.notifier)
          .activate(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var current = true;
      // The owner retires after the stale target is already persisted.
      hooks.onRebuild = (target) {
        if (target == stale) current = false;
      };
      final retired = controller.switchTo(stale, isCurrent: () => current);
      expect((await retired).isReady, isFalse);
      expect(container.read(localDataIdentityProvider), stale);
      final published = container.read(localDataPartitionControllerProvider);
      expect(published.status, LocalDataPartitionStatus.error);
      expect(published.activeIdentity, account);
      expect(published.targetIdentity, account);
      expect(await controller.retryFailedOperation(), isTrue);
      final repaired = container.read(localDataPartitionControllerProvider);
      expect(repaired.isReady, isTrue);
      expect(repaired.activeIdentity, account);
      expect(persistence.value, account);
      expect(hooks.events.last, 'rebuild:${account.safeLabel}');
    },
  );

  test(
    'retired deletion cutover leaves a blocked state, never a spinner',
    () async {
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(
            _FakePartitionHooks(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final account = LocalDataIdentity.authenticated('A');
      await container
          .read(localDataIdentityProvider.notifier)
          .activate(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var current = true;
      final deletion = controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        isCurrent: () => current,
        deleteRemoteAccount: () async => current = false,
        clearAuthStorage: () async {},
        finalizeDeletion: () async {},
      );
      expect((await deletion).isReady, isFalse);
      final published = container.read(localDataPartitionControllerProvider);
      expect(published.status, LocalDataPartitionStatus.error);
      expect(published.activeIdentity, account);
      // Startup recovery owns the durable deletion; no stale destructive retry.
      expect(await controller.retryFailedOperation(), isFalse);
    },
  );

  test('identity switches are serialized in full boundary order', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final hooks = _FakePartitionHooks();
    final firstGate = Completer<void>();
    hooks.firstChatGate = firstGate;
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );
    final first = LocalDataIdentity.authenticated('first-user');
    final second = LocalDataIdentity.authenticated('second-user');

    final firstSwitch = controller.switchTo(first);
    final secondSwitch = controller.switchTo(second);
    await Future<void>.delayed(Duration.zero);

    expect(hooks.events, ['chat']);
    expect(
      container.read(localDataPartitionControllerProvider).status,
      LocalDataPartitionStatus.switching,
    );

    firstGate.complete();
    expect((await firstSwitch).activeIdentity, first);
    expect((await secondSwitch).activeIdentity, second);
    expect(hooks.events, [
      'chat',
      'agent',
      'backup',
      'sync',
      'close',
      'rebuild:${first.safeLabel}',
      'chat',
      'agent',
      'backup',
      'sync',
      'close',
      'rebuild:${second.safeLabel}',
    ]);
    expect(persistence.writes, [first, second]);
    expect(
      container.read(localDataPartitionAccessProvider),
      LocalDataPartitionAccess.ready,
    );
  });

  test(
    'transition closes admission, drains registration only, then cancels',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      final barrier = container.read(localDataWorkAdmissionBarrierProvider);
      const outgoing = LocalDataIdentity.guest();
      final registration = barrier.acquire(outgoing);
      final networkWork = Completer<void>();
      final target = LocalDataIdentity.authenticated('target-user');

      final switching = controller.switchTo(target);
      await Future<void>.delayed(Duration.zero);

      expect(hooks.events, isEmpty);
      expect(
        () => barrier.acquire(outgoing),
        throwsA(isA<LocalDataWorkAdmissionException>()),
      );

      registration.release();
      final ready = await switching.timeout(const Duration(seconds: 1));

      expect(ready.activeIdentity, target);
      expect(networkWork.isCompleted, isFalse);
      expect(hooks.events.first, 'chat');
      barrier.acquire(target).release();
    },
  );

  for (final (outgoing, target) in [
    (const LocalDataIdentity.guest(), LocalDataIdentity.authenticated('A')),
    (LocalDataIdentity.authenticated('A'), const LocalDataIdentity.guest()),
    (
      LocalDataIdentity.authenticated('A'),
      LocalDataIdentity.authenticated('B'),
    ),
  ]) {
    test(
      '${outgoing.kind} to ${target.kind} erases before target readiness',
      () async {
        final engine = RecordingBrowserProfileEngine()
          ..releaseErasure = Completer<void>()
          ..domains.add('outgoing-sentinel.example');
        addTearDown(() {
          if (!engine.releaseErasure!.isCompleted) {
            engine.releaseErasure!.complete();
          }
        });
        final persistence = _MemoryIdentityPersistence();
        final hooks = _FakePartitionHooks();
        final container = ProviderContainer(
          overrides: [
            agentBrowserSessionServiceProvider.overrideWith(
              (ref) => AgentBrowserSessionService(
                engine: engine,
                profileGate: ref.read(agentBrowserProfileGateProvider),
              ),
            ),
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(outgoing);
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        final switching = controller.switchTo(target);
        final erasedBeforeReady = await Future.any([
          engine.erasureEntered.future.then((_) => true),
          switching.then((_) => false),
        ]).timeout(const Duration(seconds: 30));
        expect(
          erasedBeforeReady,
          isTrue,
          reason: 'erase before target is ready',
        );
        expect(engine.erasures, 1);
        expect(container.read(localDataIdentityProvider), outgoing);
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isFalse,
        );
        expect(persistence.writes, isEmpty);
        expect(hooks.events, isNot(contains('close')));
        expect(
          () => container
              .read(localDataWorkAdmissionBarrierProvider)
              .acquire(target),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );

        engine.releaseErasure!.complete();
        expect((await switching).isReady, isTrue);
        expect(engine.domains, isEmpty);
        expect(persistence.writes, [target]);
        container
            .read(localDataWorkAdmissionBarrierProvider)
            .acquire(target)
            .release();
        engine.domains.add('target-sentinel.example');
        expect((await controller.switchTo(target)).isReady, isTrue);
        expect(
          engine.erasures,
          1,
          reason: 'same identity must retain its profile',
        );
        expect(engine.domains, {'target-sentinel.example'});
      },
    );
  }

  for (final retireDuringErasure in [false, true]) {
    test('completed erasure is joined while admission stays closed '
        '(retired=$retireDuringErasure)', () async {
      final engine = RecordingBrowserProfileEngine();
      final hooks = _FakePartitionHooks()..failClose = !retireDuringErasure;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWith(
            (ref) => AgentBrowserSessionService(
              engine: engine,
              profileGate: ref.read(agentBrowserProfileGateProvider),
            ),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final account = LocalDataIdentity.authenticated('outgoing');
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var current = true;
      if (retireDuringErasure) engine.releaseErasure = Completer<void>();
      final first = controller.switchTo(
        const LocalDataIdentity.guest(),
        isCurrent: () => current,
      );
      if (retireDuringErasure) {
        await engine.erasureEntered.future;
        current = false;
        final follower = controller.switchTo(const LocalDataIdentity.guest());
        engine.releaseErasure!.complete();
        expect((await first).isReady, isFalse);
        expect((await follower).isReady, isTrue);
      } else {
        expect((await first).isReady, isFalse);
        hooks.failClose = false;
        expect(await controller.retryFailedOperation(), isTrue);
      }
      expect(engine.erasures, 1);
      expect((await controller.switchTo(account)).isReady, isTrue);
      engine.domains.add('new-login.example');
      expect(
        (await controller.switchTo(const LocalDataIdentity.guest())).isReady,
        isTrue,
      );
      expect(engine.erasures, 3, reason: 'reopened work needs fresh erasure');
      expect(engine.domains, isEmpty);
    });
  }

  for (final (failure, outcome, code) in [
    (
      const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_session_busy',
      ),
      'failed',
      AppErrorCode.agentBrowserSessionBusy,
    ),
    (
      const BrowserSessionException.timedOut(),
      'timed_out',
      AppErrorCode.agentBrowserTimedOut,
    ),
    (
      const BrowserSessionException.cancelled(),
      'cancelled',
      AppErrorCode.agentBrowserCancelled,
    ),
  ]) {
    test(
      '$outcome browser erasure permits Guest but blocks the browser until erased',
      () async {
        final logs = captureServiceFailureLogs();
        final engine = RecordingBrowserProfileEngine()..erasureError = failure;
        final persistence = _MemoryIdentityPersistence();
        final hooks = _FakePartitionHooks();
        final container = ProviderContainer(
          overrides: [
            agentBrowserSessionServiceProvider.overrideWith(
              (ref) => AgentBrowserSessionService(
                engine: engine,
                profileGate: ref.read(agentBrowserProfileGateProvider),
              ),
            ),
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        final account = LocalDataIdentity.authenticated('outgoing');
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(account);
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        final failed = await controller.switchTo(
          const LocalDataIdentity.guest(),
        );
        expect(failed.isReady, isTrue);
        expect(failed.activeIdentity, const LocalDataIdentity.guest());
        expect(persistence.writes, [const LocalDataIdentity.guest()]);
        expect(hooks.events, contains('close'));
        expect(engine.domains, isNotEmpty);
        final browser = container.read(agentBrowserSessionServiceProvider);
        final refused = await browser.openUrl(
          runId: 1,
          url: 'https://example.com',
        );
        expect(refused.errorType, 'browser_engine_unavailable');
        expect(engine.opens, 0);
        expect(
          (await SharedPreferences.getInstance()).getString(
            AgentBrowserProfileGate.pendingKey,
          ),
          isNotNull,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_native_call.$outcome'),
              contains('operation=identity_departure_erasure'),
              contains('errorCode=$code'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        engine.erasureError = null;
        final recovered = await browser.openUrl(
          runId: 1,
          url: 'https://example.com',
        );
        expect(recovered.isSuccess, isTrue);
        expect(
          (await SharedPreferences.getInstance()).containsKey(
            AgentBrowserProfileGate.pendingKey,
          ),
          isFalse,
        );
        expect(engine.domains, isEmpty);
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_native_call.ok'),
              contains('operation=identity_departure_erasure'),
            ),
          ),
        );
      },
    );
  }

  testWidgets(
    'an erase deadline permits sign-in and retains the privacy latch until native settlement',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final engine = RecordingBrowserProfileEngine()
        ..releaseErasure = Completer<void>();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWith(
            (ref) => AgentBrowserSessionService(
              engine: engine,
              profileGate: ref.read(agentBrowserProfileGateProvider),
            ),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(
            _FakePartitionHooks(),
          ),
        ],
      );
      addTearDown(container.dispose);
      addTearDown(() {
        if (!engine.releaseErasure!.isCompleted) {
          engine.releaseErasure!.complete();
        }
      });
      LocalDataPartitionState? switched;
      final target = LocalDataIdentity.authenticated('timeout-target');
      unawaited(
        container
            .read(localDataPartitionControllerProvider.notifier)
            .switchTo(target)
            .then((value) => switched = value),
      );
      await tester.pump();
      expect(engine.erasures, 1);
      expect(switched, isNull);
      await tester.pump(const Duration(seconds: 5));
      expect(switched?.isReady, isTrue);
      expect(container.read(localDataIdentityProvider), target);
      final browser = container.read(agentBrowserSessionServiceProvider);
      BrowserNavigationResult? refused;
      unawaited(
        browser
            .openUrl(runId: 1, url: 'https://example.com')
            .then((value) => refused = value),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 5));
      expect(refused?.errorType, 'browser_engine_unavailable');
      expect(engine.opens, 0);
      expect(
        engine.erasures,
        1,
        reason: 'a deadline cannot release the live erase lease',
      );
      expect(
        logs.any(
          (line) =>
              line.contains('event=agent.browser_native_call.timed_out') &&
              line.contains('errorRuntimeType=') &&
              line.contains('errorCode='),
        ),
        isTrue,
      );
      engine.releaseErasure!.complete();
      await tester.pump();
      expect(
        (await SharedPreferences.getInstance()).containsKey(
          AgentBrowserProfileGate.pendingKey,
        ),
        isFalse,
      );
      final opened = await browser.openUrl(
        runId: 1,
        url: 'https://example.com',
      );
      expect(opened.isSuccess, isTrue);
      expect(engine.opens, 1);
    },
  );

  test(
    'restart retains failed erasure and a later success unlocks the browser',
    () async {
      final engine = RecordingBrowserProfileEngine()
        ..erasureError = const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser_engine_unavailable',
        );
      ProviderContainer boot() => ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWith(
            (ref) => AgentBrowserSessionService(
              engine: engine,
              profileGate: ref.read(agentBrowserProfileGateProvider),
            ),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(
            _FakePartitionHooks(),
          ),
        ],
      );
      final first = boot();
      final target = LocalDataIdentity.authenticated('restart-target');
      expect(
        (await first
                .read(localDataPartitionControllerProvider.notifier)
                .switchTo(target))
            .isReady,
        isTrue,
      );
      final preferences = await SharedPreferences.getInstance();
      expect(
        preferences.getString(AgentBrowserProfileGate.pendingKey),
        isNotNull,
      );
      first.dispose();
      final restarted = boot();
      addTearDown(restarted.dispose);
      final browser = restarted.read(agentBrowserSessionServiceProvider);
      expect(
        (await browser.openUrl(runId: 1, url: 'https://example.com')).errorType,
        'browser_engine_unavailable',
      );
      expect(engine.opens, 0);
      expect(
        preferences.getString(AgentBrowserProfileGate.pendingKey),
        isNotNull,
      );
      engine.erasureError = null;
      expect(
        (await browser.openUrl(runId: 1, url: 'https://example.com')).isSuccess,
        isTrue,
      );
      expect(
        preferences.containsKey(AgentBrowserProfileGate.pendingKey),
        isFalse,
      );
      expect(engine.opens, 1);
    },
  );

  test(
    'a missing profile engine permits sign-in but never clears the latch',
    () async {
      final logs = captureServiceFailureLogs();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWith(
            (ref) => AgentBrowserSessionService(
              engine: const UnavailableBrowserSessionEngine(),
              profileGate: ref.read(agentBrowserProfileGateProvider),
            ),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _MemoryIdentityPersistence(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(
            _FakePartitionHooks(),
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(
        (await container
                .read(localDataPartitionControllerProvider.notifier)
                .switchTo(LocalDataIdentity.authenticated('missing-engine')))
            .isReady,
        isTrue,
      );
      expect(
        (await container
                .read(agentBrowserSessionServiceProvider)
                .openUrl(runId: 1, url: 'https://example.com'))
            .errorType,
        'browser_engine_unavailable',
      );
      expect(
        (await SharedPreferences.getInstance()).getString(
          AgentBrowserProfileGate.pendingKey,
        ),
        isNotNull,
      );
      expect(
        logs.any(
          (line) =>
              line.contains('event=agent.browser_native_call.failed') &&
              line.contains('errorCode=agent_browser_engine_unavailable'),
        ),
        isTrue,
      );
    },
  );

  test('same-identity ready no-op leaves admission usable', () async {
    final engine = RecordingBrowserProfileEngine();
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWith(
          (ref) => AgentBrowserSessionService(
            engine: engine,
            profileGate: ref.read(agentBrowserProfileGateProvider),
          ),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          _MemoryIdentityPersistence(),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _MemorySyncConfirmationPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(
          _FakePartitionHooks(),
        ),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );

    final state = await controller.switchTo(const LocalDataIdentity.guest());

    expect(state.status, LocalDataPartitionStatus.ready);
    expect(engine.erasures, 0);
    expect(engine.domains, {'signed-in.example'});
    container
        .read(localDataWorkAdmissionBarrierProvider)
        .acquire(const LocalDataIdentity.guest())
        .release();
  });

  test('identity transition waits for active backup quiescence', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final hooks = _FakePartitionHooks();
    final backupGate = Completer<void>();
    hooks.backupGate = backupGate;
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);
    final target = LocalDataIdentity.authenticated('target-user');

    final switching = container
        .read(localDataPartitionControllerProvider.notifier)
        .switchTo(target);
    await Future<void>.delayed(Duration.zero);

    expect(hooks.events, ['chat', 'agent', 'backup']);
    expect(
      container.read(localDataIdentityProvider),
      const LocalDataIdentity.guest(),
    );

    backupGate.complete();
    expect((await switching).activeIdentity, target);
  });

  for (final retireDuringClose in [false, true]) {
    final switchOwner = retireDuringClose ? 'retired' : 'current';
    test(
      'a failed switch logs local error detail for a $switchOwner owner',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        const redactionCanary = 'sk-proj-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
        final closeGate = Completer<void>();
        final hooks = _FakePartitionHooks()
          ..closeGate = closeGate
          ..closeError = FlutterError('boom-marker $redactionCanary');
        final container = ProviderContainer(
          overrides: [
            agentBrowserSessionEngineProvider.overrideWithValue(
              RecordingBrowserProfileEngine(),
            ),
            localDataIdentityPersistenceProvider.overrideWithValue(
              _MemoryIdentityPersistence(),
            ),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        final controller = container.read(
          localDataPartitionControllerProvider.notifier,
        );
        final target = LocalDataIdentity.authenticated('switch-target');
        var current = true;
        final switching = controller.switchTo(target, isCurrent: () => current);
        await pumpEventQueue();
        expect(hooks.events, contains('close'));
        current = !retireDuringClose;
        closeGate.complete();

        final failed = await switching;
        expect(failed.status, LocalDataPartitionStatus.error);
        expect(
          failed.errorCode,
          retireDuringClose
              ? AppErrorCode.localDataWorkAdmissionBlocked
              : 'FlutterError',
        );
        final failureLog = logs.singleWhere(
          (log) =>
              log.contains('event=storage.local_data_partition_switch.failed'),
        );
        expect(failureLog, contains('\n  Error type: FlutterError\n'));
        expect(failureLog, isNot(contains('boom-marker')));
        expect(failureLog, isNot(contains(redactionCanary)));
        expect(failureLog, matches(r'Stack: #0\s+\S+'));
        expect(failureLog, contains(' step=close_database'));
        expect(failureLog, contains(' operationId='));
        expect(failureLog, contains(' elapsedMs='));
      },
    );
  }

  test('a successful switch logs start, each step in order, then ok', () async {
    final logs = captureServiceFailureLogs();
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          _MemoryIdentityPersistence(),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _MemorySyncConfirmationPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(
          _FakePartitionHooks(),
        ),
      ],
    );
    addTearDown(container.dispose);

    final state = await container
        .read(localDataPartitionControllerProvider.notifier)
        .switchTo(LocalDataIdentity.authenticated('private-user-id'));

    expect(state.isReady, isTrue);
    final lines = logs
        .where((line) => line.contains('event=storage.local_data_partition'))
        .toList();
    String? field(String line, String key) =>
        RegExp('(?:^| )$key=(\\S+)').firstMatch(line)?.group(1);
    expect(
      [
        for (final line in lines)
          [
            RegExp(r'event=storage\.(\S+)').firstMatch(line)!.group(1),
            field(line, 'step'),
          ].nonNulls.join(' '),
      ],
      [
        'local_data_partition_switch.started',
        'local_data_partition_switch.progress admission_idle',
        'local_data_partition_switch.progress cancel_chat_streaming',
        'local_data_partition_switch.progress cancel_agent_runs',
        'local_data_partition_switch.progress quiesce_backups',
        'local_data_partition_switch.progress export_idle',
        'local_data_partition_switch.progress quiesce_sync',
        'local_data_partition_switch.progress browser_identity_erasure',
        'local_data_partition_switch.progress close_database',
        'local_data_partition_switch.progress activate_identity',
        'local_data_partition_switch.progress activate_sync_confirmation',
        'local_data_partition_switch.progress rebuild',
        'local_data_partition.ok',
      ],
      reason: lines.join('\n'),
    );
    expect(lines.first, contains('activeKind=guest'));
    expect(lines.first, contains('targetKind=authenticated'));
    final operationId = field(lines.first, 'operationId');
    expect(operationId, isNotNull);
    for (final line in lines) {
      expect(field(line, 'operationId'), operationId, reason: line);
      expect(line, isNot(contains('private-user-id')));
    }
    for (final line in lines.skip(1)) {
      expect(field(line, 'elapsedMs'), isNotNull, reason: line);
    }
  });

  test('a failing switch step logs the failed event with its step', () async {
    final logs = captureServiceFailureLogs();
    final container = ProviderContainer(
      overrides: [
        localDataIdentityPersistenceProvider.overrideWithValue(
          _MemoryIdentityPersistence(),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _MemorySyncConfirmationPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(
          _FakePartitionHooks()..failQuiescence = 'sync',
        ),
      ],
    );
    addTearDown(container.dispose);

    final state = await container
        .read(localDataPartitionControllerProvider.notifier)
        .switchTo(LocalDataIdentity.authenticated('private-user-id'));

    expect(state.status, LocalDataPartitionStatus.error);
    final lines = logs
        .where((line) => line.contains('event=storage.local_data_partition'))
        .toList();
    final started = lines.singleWhere(
      (line) => line.contains('local_data_partition_switch.started '),
    );
    final operationId = RegExp(r' operationId=(\S+)').firstMatch(started);
    expect(operationId, isNotNull, reason: started);
    expect(
      lines.last,
      allOf(
        contains('event=storage.local_data_partition_switch.failed '),
        contains(' step=quiesce_sync'),
        contains(' operationId=${operationId!.group(1)}'),
        contains(' elapsedMs='),
        contains(' activeKind=guest'),
        contains(' targetKind=authenticated'),
        isNot(contains('private-user-id')),
      ),
    );
    expect(
      [
        for (final line in lines.where((line) => line.contains('.progress ')))
          RegExp(r' step=(\S+)').firstMatch(line)!.group(1),
      ],
      [
        'admission_idle',
        'cancel_chat_streaming',
        'cancel_agent_runs',
        'quiesce_backups',
        'export_idle',
      ],
    );
    expect(lines, isNot(contains(contains('local_data_partition.ok'))));
  });

  test('a failed boundary remains blocked and exposes no raw error', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final hooks = _FakePartitionHooks()..failClose = true;
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );
    final target = LocalDataIdentity.authenticated('private-user-id');

    final failed = await controller.switchTo(target);

    expect(failed.status, LocalDataPartitionStatus.error);
    expect(failed.activeIdentity, const LocalDataIdentity.guest());
    expect(failed.targetIdentity, target);
    expect(failed.errorCode, 'StateError');
    expect(failed.errorCode, isNot(contains('private-user-id')));
    expect(
      container.read(localDataPartitionAccessProvider),
      LocalDataPartitionAccess.error,
    );
    expect(persistence.writes, isEmpty);
    expect(hooks.events, ['chat', 'agent', 'backup', 'sync', 'close']);
    expect(
      () => container
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(const LocalDataIdentity.guest()),
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );

    hooks.failClose = false;
    expect(await controller.retryFailedOperation(), isTrue);
    final retried = container.read(localDataPartitionControllerProvider);
    expect(retried.status, LocalDataPartitionStatus.ready);
    expect(retried.activeIdentity, target);
    container
        .read(localDataWorkAdmissionBarrierProvider)
        .acquire(target)
        .release();
  });

  test(
    'a LoggableError exposes its stable code instead of its runtime type',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks()..closeError = _StableCodeError();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final target = LocalDataIdentity.authenticated('stable-code-user');

      final failed = await container
          .read(localDataPartitionControllerProvider.notifier)
          .switchTo(target);

      expect(failed.status, LocalDataPartitionStatus.error);
      expect(failed.errorCode, AppErrorCode.remoteAccountDeletionPending);
      expect(
        failed.errorCode,
        isNot(_StableCodeError().runtimeType.toString()),
      );
    },
  );

  test(
    'a real database encryption failure exposes its stable literal',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      const error = DatabaseEncryptionException(
        'private database key and path detail',
      );
      final hooks = _FakePartitionHooks()..closeError = error;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);

      final failed = await container
          .read(localDataPartitionControllerProvider.notifier)
          .switchTo(LocalDataIdentity.authenticated('stable-database-code'));

      expect(failed.status, LocalDataPartitionStatus.error);
      expect(failed.errorCode, AppErrorCode.databaseEncryptionFailed);
      expect(failed.errorCode, isNot(error.runtimeType.toString()));
      expect(failed.errorCode, isNot(contains('private')));
    },
  );

  test('switch loads the target persisted sync-confirmation gate', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final target = LocalDataIdentity.authenticated('target-with-import');
    confirmationPersistence.requiredIdentities.add(target);
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionServiceProvider.overrideWithValue(
          AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(
          _FakePartitionHooks(),
        ),
      ],
    );
    addTearDown(container.dispose);

    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .switchTo(target);

    expect(result.status, LocalDataPartitionStatus.ready);
    final confirmation = container.read(localDataSyncConfirmationProvider);
    expect(confirmation.identity, target);
    expect(confirmation.isRequired, isTrue);
  });
  for (final afterMarker in [false, true]) {
    test(
      'deletion interrupted ${afterMarker ? "after" : "before"} marker keeps identity and restart fenced',
      () async {
        final persistence = _MemoryIdentityPersistence();
        final account = LocalDataIdentity.authenticated('deletion-crash');
        persistence.value = account;
        final engine = RecordingBrowserProfileEngine()
          ..erasureError = StateError('erase refused');
        final gate = AgentBrowserProfileGate(
          erase: engine.forgetAllData,
          preferences: afterMarker
              ? SharedPreferences.getInstance
              : () async => throw StateError('marker write refused'),
        );
        final container = ProviderContainer(
          overrides: [
            agentBrowserProfileGateProvider.overrideWithValue(gate),
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(
              _FakePartitionHooks(),
            ),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(account);
        var remoteCalled = false;
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .deleteActiveAccountAndSwitchToGuest(
              expectedIdentity: account,
              deleteRemoteAccount: () async {
                remoteCalled = true;
                throw StateError('cutover interrupted');
              },
              clearAuthStorage: () async {},
              finalizeDeletion: () async {},
            );
        expect(result.isReady, isFalse);
        expect(remoteCalled, afterMarker);
        expect(persistence.writes, isEmpty);
        expect(container.read(localDataIdentityProvider), account);
        container.dispose();
        final preferences = await SharedPreferences.getInstance();
        expect(
          preferences.containsKey(AgentBrowserProfileGate.pendingKey),
          afterMarker,
        );
        if (afterMarker) {
          final restarted = AgentBrowserProfileGate(
            erase: engine.forgetAllData,
          );
          await expectLater(
            restarted.requireReady(),
            throwsA(isA<BrowserSessionException>()),
          );
          expect(restarted.isReady, isFalse);
          engine.erasureError = null;
          await restarted.requireReady();
          expect(restarted.isReady, isTrue);
        }
      },
    );
  }

  // Account deletion must use the same privacy latch as auth cutovers.
  for (final hangs in [false, true]) {
    testWidgets(
      'account deletion ${hangs ? "deadline" : "failure"} publishes Guest with durable browser refusal',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final engine = RecordingBrowserProfileEngine()
          ..erasureError = StateError('https://private.example/cookie/path');
        if (hangs) engine.releaseErasure = Completer<void>();
        final hooks = _FakePartitionHooks()..firstChatGate = Completer<void>();
        final chatGate = hooks.firstChatGate!;
        final persistence = _MemoryIdentityPersistence();
        final account = LocalDataIdentity.authenticated('deleting-account');
        persistence.value = account;
        final container = ProviderContainer(
          overrides: [
            agentBrowserSessionServiceProvider.overrideWith(
              (ref) => AgentBrowserSessionService(
                engine: engine,
                profileGate: ref.read(agentBrowserProfileGateProvider),
              ),
            ),
            localDataIdentityPersistenceProvider.overrideWithValue(persistence),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _MemorySyncConfirmationPersistence(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        addTearDown(() {
          if (!chatGate.isCompleted) chatGate.complete();
          if (hangs && !engine.releaseErasure!.isCompleted) {
            engine.releaseErasure!.complete();
          }
        });
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(account);
        final browser = container.read(agentBrowserSessionServiceProvider);
        final preferences = await SharedPreferences.getInstance();
        var remoteDeleted = false;
        var markerBeforeCommit = false;
        LocalDataPartitionState? result;
        unawaited(
          container
              .read(localDataPartitionControllerProvider.notifier)
              .deleteActiveAccountAndSwitchToGuest(
                expectedIdentity: account,
                deleteRemoteAccount: () async {
                  markerBeforeCommit =
                      preferences.containsKey(
                        AgentBrowserProfileGate.pendingKey,
                      ) &&
                      persistence.writes.isEmpty &&
                      container.read(localDataIdentityProvider) == account;
                  remoteDeleted = true;
                },
                clearAuthStorage: () async {},
                finalizeDeletion: () async {},
              )
              .then((value) => result = value),
        );
        await tester.pump();
        expect(engine.erasures, 0);
        // Admission has closed, but erasure and its marker have not started.
        expect(
          (await browser.openUrl(
            runId: 1,
            url: 'https://example.com',
          )).isSuccess,
          isFalse,
        );
        expect(engine.opens, 0);
        chatGate.complete();
        await tester.pump();
        expect(engine.erasures, 1);
        if (hangs) {
          expect(result, isNull);
          await tester.pump(const Duration(seconds: 5));
        }
        expect(result?.isReady, isTrue);
        expect(remoteDeleted, isTrue);
        expect(markerBeforeCommit, isTrue);
        expect(persistence.writes, [const LocalDataIdentity.guest()]);
        expect(
          preferences.containsKey(AgentBrowserProfileGate.pendingKey),
          isTrue,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=agent.browser_erase_pending.observed'),
              contains('trigger=account_deletion'),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains(
                'event=agent.browser_erase.${hangs ? "timed_out" : "failed"}',
              ),
              contains('causeClass=${hangs ? "timeout" : "unknown"}'),
            ),
          ),
        );
        BrowserNavigationResult? refused;
        unawaited(
          browser
              .openUrl(runId: 1, url: 'https://example.com')
              .then((value) => refused = value),
        );
        await tester.pump();
        if (hangs) await tester.pump(const Duration(seconds: 5));
        expect(refused?.isSuccess, isFalse);
        expect(engine.opens, 0);
        if (hangs) {
          // A timeout retains serialization until the native erase settles.
          engine.releaseErasure!.complete();
          await tester.pump();
        }
        // A restarted gate must independently read the durable latch.
        final restarted = AgentBrowserProfileGate(erase: engine.forgetAllData);
        await expectLater(
          restarted.requireReady(),
          throwsA(isA<BrowserSessionException>()),
        );
        expect(restarted.isReady, isFalse);
        engine.erasureError = null;
        await restarted.requireReady();
        expect(
          preferences.containsKey(AgentBrowserProfileGate.pendingKey),
          isFalse,
        );
        expect(
          (await browser.openUrl(
            runId: 1,
            url: 'https://example.com',
          )).isSuccess,
          isTrue,
        );
        for (final line in logs.where(
          (line) => line.contains('event=agent.browser_erase'),
        )) {
          expect(
            line,
            isNot(
              anyOf(
                contains('https://'),
                contains('private.example'),
                contains('cookie'),
                contains('/path'),
              ),
            ),
          );
        }
      },
    );
  }

  test(
    'account deletion erases outgoing data before closing and publishing Guest',
    () async {
      final events = <String>[];
      final persistence = _MemoryIdentityPersistence(events: events);
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks(events: events);
      final account = LocalDataIdentity.authenticated('outgoing-account');
      persistence.value = account;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );

      final result = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async => events.add('remote-delete'),
        clearAuthStorage: () async => events.add('auth-storage'),
        finalizeDeletion: () async => events.add('finalize-deletion'),
      );

      expect(result.status, LocalDataPartitionStatus.ready);
      expect(result.activeIdentity, const LocalDataIdentity.guest());
      expect(events, [
        'chat',
        'agent',
        'backup',
        'sync',
        'remote-delete',
        'auth-storage',
        'erase-active:${account.safeLabel}',
        'close',
        'erase-closed:${account.safeLabel}',
        'finalize-deletion',
        'publish:guest',
        'rebuild:guest',
      ]);
    },
  );

  test(
    'active account erasure failure blocks cutover without closing or Guest',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks()..failEraseActive = true;
      final account = LocalDataIdentity.authenticated('outgoing-private-id');
      persistence.value = account;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);

      final result = await container
          .read(localDataPartitionControllerProvider.notifier)
          .deleteActiveAccountAndSwitchToGuest(
            expectedIdentity: account,
            deleteRemoteAccount: () async {},
            clearAuthStorage: () async {},
            finalizeDeletion: () async {},
          );

      expect(result.status, LocalDataPartitionStatus.error);
      expect(result.activeIdentity, account);
      expect(result.targetIdentity, const LocalDataIdentity.guest());
      expect(result.errorCode, AppErrorCode.accountDeletionFailed);
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.account_deletion_cutover.failed'),
            contains('errorCode=account_deletion_failed'),
          ),
        ),
      );
      expect(persistence.writes, isEmpty);
      expect(hooks.events, [
        'chat',
        'agent',
        'backup',
        'sync',
        'erase-active:${account.safeLabel}',
      ]);
      expect(
        container.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.error,
      );
    },
  );

  test(
    'closed database erasure failure resumes from the failed stage',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks()..failEraseClosed = true;
      final account = LocalDataIdentity.authenticated('outgoing-private-id');
      persistence.value = account;
      var remoteDeleteCalls = 0;
      var authClearCalls = 0;
      var finalizeCalls = 0;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);

      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      final result = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async => remoteDeleteCalls++,
        clearAuthStorage: () async => authClearCalls++,
        finalizeDeletion: () async => finalizeCalls++,
      );

      expect(result.status, LocalDataPartitionStatus.error);
      expect(result.activeIdentity, account);
      expect(persistence.writes, isEmpty);
      expect(hooks.events, [
        'chat',
        'agent',
        'backup',
        'sync',
        'erase-active:${account.safeLabel}',
        'close',
        'erase-closed:${account.safeLabel}',
      ]);
      expect(
        hooks.events.where((event) => event.startsWith('rebuild:')),
        isEmpty,
      );
      hooks.failEraseClosed = false;
      expect(await controller.retryFailedOperation(), isTrue);
      expect(remoteDeleteCalls, 1);
      expect(authClearCalls, 1);
      expect(finalizeCalls, 1);
      expect(
        hooks.events.where(
          (event) => event == 'erase-active:${account.safeLabel}',
        ),
        hasLength(1),
      );
      expect(
        container.read(localDataPartitionControllerProvider).activeIdentity,
        const LocalDataIdentity.guest(),
      );
    },
  );
  test('retry finalizes deletion before publishing Guest', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final hooks = _FakePartitionHooks();
    final account = LocalDataIdentity.authenticated('deletion-retry-account');
    persistence.value = account;
    var authClearCalls = 0;
    var remoteDeleteCalls = 0;
    var finalizeCalls = 0;
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);
    container.read(localDataIdentityProvider.notifier).setForTesting(account);
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );

    final failed = await controller.deleteActiveAccountAndSwitchToGuest(
      expectedIdentity: account,
      deleteRemoteAccount: () async => remoteDeleteCalls++,
      clearAuthStorage: () async => authClearCalls++,
      finalizeDeletion: () async {
        finalizeCalls++;
        if (finalizeCalls == 1) {
          throw StateError('simulated finalization interruption');
        }
      },
    );
    expect(failed.status, LocalDataPartitionStatus.error);

    expect(await controller.retryFailedOperation(), isTrue);

    expect(authClearCalls, 1);
    expect(remoteDeleteCalls, 1);
    expect(finalizeCalls, 2);
    expect(
      container.read(localDataPartitionControllerProvider).activeIdentity,
      const LocalDataIdentity.guest(),
    );
    expect(
      hooks.events.where(
        (event) => event == 'erase-active:${account.safeLabel}',
      ),
      hasLength(1),
    );
  });

  group('a confirmed deletion rereads its intent on Retry', () {
    final account = LocalDataIdentity.authenticated('recheck-account');
    final sent = LocalDataAccountErasureIntent(
      identity: account,
      capability: base64Encode(List.filled(32, 1)),
    );
    late List<String> logs;

    setUp(() {
      logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final platform = FlutterSecureStoragePlatform.instance;
      addTearDown(() => FlutterSecureStoragePlatform.instance = platform);
    });

    /// The production intent store over [storage], seeded with [sent].
    ProviderContainer build(_FakePartitionHooks hooks, _IntentStorage storage) {
      FlutterSecureStoragePlatform.instance = storage;
      storage.data[_intentKey] = _encodeIntent(sent);
      final persistence = _MemoryIdentityPersistence()..value = account;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _MemorySyncConfirmationPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      return container;
    }

    test('retry after a failed artifact erase: a replaced intent skips the '
        'artifact erase and keeps the new intent', () async {
      final hooks = _FakePartitionHooks()..failEraseClosed = true;
      final storage = _IntentStorage();
      final container = build(hooks, storage);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var finalizeCalls = 0;

      final failed = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async {},
        confirmedRemoteIntent: () => sent,
        clearAuthStorage: () async {},
        finalizeDeletion: () async => finalizeCalls++,
      );
      expect(failed.status, LocalDataPartitionStatus.error);
      final erasedClosed = 'erase-closed:${account.safeLabel}';
      expect(hooks.events.where((e) => e == erasedClosed), hasLength(1));

      final replacement = LocalDataAccountErasureIntent(
        identity: account,
        capability: base64Encode(List.filled(32, 2)),
      );
      storage.data[_intentKey] = _encodeIntent(replacement);
      hooks.failEraseClosed = false;
      expect(await controller.retryFailedOperation(), isTrue);

      expect(hooks.events.where((e) => e == erasedClosed), hasLength(1));
      expect(finalizeCalls, 0);
      expect(storage.data[_intentKey], _encodeIntent(replacement));
      final state = container.read(localDataPartitionControllerProvider);
      expect(state.status, LocalDataPartitionStatus.error);
      expect(state.errorCode, AppErrorCode.localAccountDeletionCutoverFailed);
      expect(
        logs.where(
          (line) =>
              line.contains('event=storage.account_deletion_cutover.failed') &&
              line.contains('step=closed_erase') &&
              line.contains('intentState=replaced'),
        ),
        isNotEmpty,
      );
    });

    test('retry after a failed active erase: a replaced intent skips the '
        'active erase and keeps the new intent', () async {
      final hooks = _FakePartitionHooks()..failEraseActive = true;
      final storage = _IntentStorage();
      final container = build(hooks, storage);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var finalizeCalls = 0;

      final failed = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async {},
        confirmedRemoteIntent: () => sent,
        clearAuthStorage: () async {},
        finalizeDeletion: () async => finalizeCalls++,
      );
      expect(failed.status, LocalDataPartitionStatus.error);
      final erasedActive = 'erase-active:${account.safeLabel}';
      expect(hooks.events.where((e) => e == erasedActive), hasLength(1));

      final replacement = LocalDataAccountErasureIntent(
        identity: account,
        capability: base64Encode(List.filled(32, 2)),
      );
      storage.data[_intentKey] = _encodeIntent(replacement);
      hooks.failEraseActive = false;
      expect(await controller.retryFailedOperation(), isTrue);

      expect(hooks.events.where((e) => e == erasedActive), hasLength(1));
      expect(
        hooks.events,
        isNot(contains('erase-closed:${account.safeLabel}')),
      );
      expect(finalizeCalls, 0);
      expect(storage.data[_intentKey], _encodeIntent(replacement));
      final state = container.read(localDataPartitionControllerProvider);
      expect(state.status, LocalDataPartitionStatus.error);
      expect(state.errorCode, AppErrorCode.localAccountDeletionCutoverFailed);
      expect(
        logs.where(
          (line) =>
              line.contains('event=storage.account_deletion_cutover.failed') &&
              line.contains('step=active_erase') &&
              line.contains('intentState=replaced'),
        ),
        isNotEmpty,
      );
    });

    test('retry after a failed auth clear: an absent intent still clears '
        'auth, wipes, erases artifacts and reaches Guest', () async {
      final hooks = _FakePartitionHooks();
      final storage = _IntentStorage();
      final container = build(hooks, storage);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      var authClearCalls = 0;
      var remoteCalls = 0;

      final failed = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async => remoteCalls++,
        confirmedRemoteIntent: () => sent,
        clearAuthStorage: () async {
          authClearCalls++;
          if (authClearCalls == 1) throw StateError('synthetic auth clear');
        },
        finalizeDeletion: () async {},
      );
      expect(failed.status, LocalDataPartitionStatus.error);
      expect(
        hooks.events,
        isNot(contains('erase-active:${account.safeLabel}')),
      );

      storage.data.remove(_intentKey);
      logs.clear();
      expect(await controller.retryFailedOperation(), isTrue);

      expect(remoteCalls, 1);
      expect(authClearCalls, 2);
      expect(
        hooks.events,
        containsAllInOrder([
          'erase-active:${account.safeLabel}',
          'close',
          'erase-closed:${account.safeLabel}',
          'rebuild:${const LocalDataIdentity.guest().safeLabel}',
        ]),
      );
      expect(
        container.read(localDataPartitionControllerProvider).activeIdentity,
        const LocalDataIdentity.guest(),
      );
      expect(
        logs.where(
          (line) =>
              line.contains(
                'event=storage.account_deletion_cutover.progress',
              ) &&
              line.contains('stage=intent_recheck') &&
              line.contains('step=auth_clear') &&
              line.contains('intentState=absent'),
        ),
        isNotEmpty,
      );
    });

    test('a cutover given no confirmed intent never reads the intent '
        'store', () async {
      final hooks = _FakePartitionHooks()..failEraseClosed = true;
      final storage = _IntentStorage(refuseIntentReads: true);
      final container = build(hooks, storage);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );

      final failed = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async {},
        clearAuthStorage: () async {},
        finalizeDeletion: () async {},
      );
      expect(failed.status, LocalDataPartitionStatus.error);
      hooks.failEraseClosed = false;
      expect(await controller.retryFailedOperation(), isTrue);

      expect(
        container.read(localDataPartitionControllerProvider).activeIdentity,
        const LocalDataIdentity.guest(),
      );
      expect(storage.intentReads, 0);
      expect(logs.join('\n'), isNot(contains('stage=intent_recheck')));
    });
  });

  test(
    'auth sign-out cannot bypass failed deletion finalization and observation resumes',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks();
      final account = LocalDataIdentity.authenticated('deletion-auth-race');
      final nextAccount = LocalDataIdentity.authenticated('next-account');
      persistence.value = account;
      final authIds = StreamController<String?>();
      addTearDown(authIds.close);
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      container.read(localDataIdentityProvider.notifier).setForTesting(account);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      controller.observeAuthenticatedUserIds(authIds.stream);
      var finalizeCalls = 0;

      final failed = await controller.deleteActiveAccountAndSwitchToGuest(
        expectedIdentity: account,
        deleteRemoteAccount: () async {},
        clearAuthStorage: () async {},
        finalizeDeletion: () async {
          finalizeCalls++;
          if (finalizeCalls == 1) {
            authIds.add(null);
            await Future<void>.delayed(Duration.zero);
            throw StateError('sign-out completed before intent clear');
          }
        },
      );
      await Future<void>.delayed(Duration.zero);

      expect(failed.status, LocalDataPartitionStatus.error);
      expect(failed.activeIdentity, account);
      expect(
        container.read(localDataPartitionAccessProvider),
        LocalDataPartitionAccess.error,
      );

      expect(await controller.retryFailedOperation(), isTrue);
      expect(
        container.read(localDataPartitionControllerProvider).activeIdentity,
        const LocalDataIdentity.guest(),
      );

      authIds.add(nextAccount.userId);
      for (var i = 0; i < 20 && persistence.value != nextAccount; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(persistence.value, nextAccount);
      expect(
        container.read(localDataPartitionControllerProvider).activeIdentity,
        nextAccount,
      );
    },
  );

  for (final failedStage in ['admission', 'chat', 'agent', 'backup', 'sync']) {
    test(
      'replacement keeps failed $failedStage teardown blocked with prepare',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final hooks = _FakePartitionHooks()..failQuiescence = failedStage;
        final container = ProviderContainer(
          overrides: [
            agentBrowserSessionEngineProvider.overrideWithValue(
              RecordingBrowserProfileEngine(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        final barrier = container.read(localDataWorkAdmissionBarrierProvider);
        if (failedStage == 'admission') {
          barrier.addCloseHook(
            () async => throw StateError('injected admission failure'),
          );
        }
        var prepared = false;
        final result = await container
            .read(localDataPartitionControllerProvider.notifier)
            .replaceActiveDatabase(
              prepare: () async {
                prepared = true;
              },
              install: () async => fail('must not install'),
              canResumePreviousDatabase: (_) => true,
            );
        expect(result.success, isFalse);
        expect(prepared, isFalse);
        expect(
          hooks.events.where((event) => event.startsWith('rebuild:')),
          isEmpty,
        );
        expect(hooks.events, isNot(contains('close')));
        expect(
          container.read(localDataPartitionAccessProvider),
          LocalDataPartitionAccess.error,
        );
        expect(
          () => barrier.acquire(const LocalDataIdentity.guest()),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        expect(
          logs,
          contains(contains('event=storage.database_replacement.failed')),
        );
      },
    );
  }

  for (final failClose in [false, true]) {
    test(
      'preparation refusal joins closure before recovery (failClose=$failClose)',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final closeGate = Completer<void>();
        final hooks = _FakePartitionHooks()
          ..closeGate = closeGate
          ..failClose = failClose;
        final container = ProviderContainer(
          overrides: [
            agentBrowserSessionEngineProvider.overrideWithValue(
              RecordingBrowserProfileEngine(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(hooks),
          ],
        );
        addTearDown(container.dispose);
        final operation = container
            .read(localDataPartitionControllerProvider.notifier)
            .replaceActiveDatabase(
              prepare: () async =>
                  throw StateError('injected preparation refusal'),
              install: () async => fail('must not install'),
              canResumePreviousDatabase: (_) => true,
            );
        await Future<void>.delayed(Duration.zero);
        final eventsBeforeClose = List<String>.of(hooks.events);
        final accessBeforeClose = container.read(
          localDataPartitionAccessProvider,
        );
        closeGate.complete();
        final result = await operation;
        expect(eventsBeforeClose, ['chat', 'agent', 'backup', 'sync', 'close']);
        expect(accessBeforeClose, LocalDataPartitionAccess.switching);
        expect(result.success, isFalse);
        expect(result.recoveredPreviousDatabase, isFalse);
        expect(
          container.read(localDataPartitionAccessProvider),
          failClose
              ? LocalDataPartitionAccess.error
              : LocalDataPartitionAccess.ready,
        );
        expect(
          hooks.events.where((event) => event.startsWith('rebuild:')),
          hasLength(failClose ? 0 : 1),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('stage=preparing_replacement'),
              contains('errorCode=database_restore_recovery_unavailable'),
            ),
          ),
        );
        if (failClose) {
          expect(
            logs,
            contains(contains('event=storage.database_replacement.failed')),
          );
        }
      },
    );
  }

  test('database replacement reports every ordered cutover stage', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final hooks = _FakePartitionHooks();
    final stages = <LocalDataDatabaseReplacementStage>[];
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);

    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .replaceActiveDatabase(
          prepare: () async {},
          install: () async {},
          canResumePreviousDatabase: (_) => false,
          onStage: stages.add,
        );

    expect(result.success, isTrue);
    expect(stages, [
      LocalDataDatabaseReplacementStage.waitingForWorkAdmission,
      LocalDataDatabaseReplacementStage.cancellingChatStreaming,
      LocalDataDatabaseReplacementStage.cancellingAgentRuns,
      LocalDataDatabaseReplacementStage.quiescingBackups,
      LocalDataDatabaseReplacementStage.waitingForExports,
      LocalDataDatabaseReplacementStage.quiescingSync,
      LocalDataDatabaseReplacementStage.preparingReplacement,
      LocalDataDatabaseReplacementStage.closingDatabase,
      LocalDataDatabaseReplacementStage.installingDatabase,
      LocalDataDatabaseReplacementStage.rebuildingProviders,
      LocalDataDatabaseReplacementStage.finalizingRestore,
    ]);
  });

  test('unexpected replacement recovery errors have a stable code', () async {
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(
          _MemoryIdentityPersistence(),
        ),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          _MemorySyncConfirmationPersistence(),
        ),
        localDataPartitionHooksProvider.overrideWithValue(
          _FakePartitionHooks(),
        ),
      ],
    );
    addTearDown(container.dispose);
    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .replaceActiveDatabase(
          install: () async => throw StateError('injected install failure'),
          canResumePreviousDatabase: (_) => true,
          rollbackSidecars: () async =>
              throw StateError('injected recovery failure'),
        );
    expect(result.success, isFalse);
    expect(result.errorCode, AppErrorCode.databaseRestoreRecoveryUnavailable);
    expect(
      container.read(localDataPartitionControllerProvider).errorCode,
      AppErrorCode.databaseRestoreRecoveryUnavailable,
    );
  });

  test(
    'retry recovers same-identity database without replaying install',
    () async {
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks();
      var installCalls = 0;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );

      final failed = await controller.replaceActiveDatabase(
        install: () async {
          installCalls++;
          if (installCalls == 1) throw StateError('install failed');
        },
        canResumePreviousDatabase: (_) => false,
      );
      expect(failed.success, isFalse);
      expect(
        container.read(localDataPartitionControllerProvider).status,
        LocalDataPartitionStatus.error,
      );

      expect(await controller.retryFailedOperation(), isTrue);

      expect(installCalls, 1);
      expect(
        container.read(localDataPartitionControllerProvider).status,
        LocalDataPartitionStatus.ready,
      );
    },
  );

  test('post-install rebuild failure reports previous DB recovered', () async {
    final persistence = _MemoryIdentityPersistence();
    final confirmationPersistence = _MemorySyncConfirmationPersistence();
    final hooks = _FakePartitionHooks()..rebuildFailuresRemaining = 1;
    final container = ProviderContainer(
      overrides: [
        agentBrowserSessionEngineProvider.overrideWithValue(
          RecordingBrowserProfileEngine(),
        ),
        localDataIdentityPersistenceProvider.overrideWithValue(persistence),
        localDataSyncConfirmationPersistenceProvider.overrideWithValue(
          confirmationPersistence,
        ),
        localDataPartitionHooksProvider.overrideWithValue(hooks),
      ],
    );
    addTearDown(container.dispose);

    final result = await container
        .read(localDataPartitionControllerProvider.notifier)
        .replaceActiveDatabase(
          install: () async {},
          canResumePreviousDatabase: (_) => true,
        );

    expect(result.success, isFalse);
    expect(result.recoveredPreviousDatabase, isTrue);
    expect(
      container.read(localDataPartitionControllerProvider).status,
      LocalDataPartitionStatus.ready,
    );
    expect(
      container.read(localDataPartitionAccessProvider),
      LocalDataPartitionAccess.ready,
    );
  });

  test(
    'post-install failure rolls sidecars back before rebuilding restored DB',
    () async {
      final events = <String>[];
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks(events: events)
        ..rebuildFailuresRemaining = 1;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);

      final result = await container
          .read(localDataPartitionControllerProvider.notifier)
          .replaceActiveDatabase(
            install: () async {},
            canResumePreviousDatabase: (_) => true,
            rollbackSidecars: () async {
              events.add('sidecar-rollback');
            },
          );

      expect(result.recoveredPreviousDatabase, isTrue);
      expect(
        events.where((event) => event.startsWith('rebuild:')),
        hasLength(2),
      );
      expect(events, contains('sidecar-rollback'));
      expect(
        events.indexOf('sidecar-rollback'),
        lessThan(
          events.lastIndexWhere((event) => event.startsWith('rebuild:')),
        ),
      );
    },
  );

  test(
    'post-install rebuild failure restores the durable rollback immediately',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'unbound-partition-replacement-',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final liveFile = File(p.join(root.path, 'live.sqlite'));
      final candidate = File(p.join(root.path, 'candidate.sqlite'));
      await _createEmptyDatabase(liveFile, marker: 11);
      await _createEmptyDatabase(candidate, marker: 22);
      final database = AppDatabase.forTesting(
        NativeDatabase(liveFile),
        databaseFileOverride: liveFile,
      );
      final persistence = _MemoryIdentityPersistence();
      final confirmationPersistence = _MemorySyncConfirmationPersistence();
      final hooks = _FakePartitionHooks()..rebuildFailuresRemaining = 1;
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionEngineProvider.overrideWithValue(
            RecordingBrowserProfileEngine(),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(persistence),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            confirmationPersistence,
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final controller = container.read(
        localDataPartitionControllerProvider.notifier,
      );

      final failed = await controller.replaceActiveDatabase(
        install: () => database.closeAndReplace(candidate),
        canResumePreviousDatabase: (error) =>
            error is DatabaseRestoreException &&
            error.canResumePreviousDatabase,
      );

      expect(failed.success, isFalse);
      expect(failed.recoveredPreviousDatabase, isTrue);
      expect(
        container.read(localDataPartitionControllerProvider).status,
        LocalDataPartitionStatus.ready,
      );
      expect(await File('${liveFile.path}.restore-rollback').exists(), isFalse);
      final restored = AppDatabase.forTesting(NativeDatabase(liveFile));
      addTearDown(restored.close);
      final marker = await restored
          .customSelect('PRAGMA application_id')
          .getSingle();
      expect(marker.read<int>('application_id'), 11);
    },
  );
}
