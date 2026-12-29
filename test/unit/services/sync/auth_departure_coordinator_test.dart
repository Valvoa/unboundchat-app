// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../helpers/recording_browser_profile_engine.dart';

import '../../../helpers/service_failure_logs.dart';

final class _IdentityStore implements LocalDataIdentityPersistence {
  LocalDataIdentity value = const LocalDataIdentity.guest();

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async => value = identity;
}

final class _ConfirmationStore implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

final class _CutoverHooks implements LocalDataPartitionHooks {
  final rebuilds = <String>[];
  bool failNextClose = false;

  @override
  Future<void> cancelChatStreamingIfActive() async {}

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {
    if (!failNextClose) return;
    failNextClose = false;
    throw StateError('fixture close failure');
  }

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async =>
      throw StateError('Unexpected account erasure');

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async =>
      throw StateError('Unexpected account erasure');

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    rebuilds.add(targetIdentity.userId ?? 'guest');
  }
}

String _sessionJson(String id) => jsonEncode({
  'access_token': 'fixture-access-$id',
  'refresh_token': 'fixture-refresh-$id',
  'token_type': 'bearer',
  'expires_in': 3600,
  'user': {
    'id': id,
    'aud': 'authenticated',
    'role': 'authenticated',
    'email': '$id@fixture.invalid',
    'created_at': '2026-10-02T00:00:00Z',
    'app_metadata': <String, dynamic>{},
    'user_metadata': <String, dynamic>{},
  },
});

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'preview rearm throw preserves the accepted relay and next lease',
    () async {
      final logs = captureServiceFailureLogs();
      final coordinator = AuthDepartureCoordinator();
      final prepareError = StateError('private fixture preparation sentinel');
      final previewError = StateError('private fixture preview sentinel');
      var relayWrites = 0;
      var previewCalls = 0;
      await coordinator.bind(
        owner: Object(),
        prepare: () async => throw prepareError,
        captureLocalRelease: () => () {
          relayWrites++;
          return AuthDepartureLocalReleaseDecision.releasedRelayOnly;
        },
      );
      final first = await coordinator.beginAuthDeparture();
      final queued = coordinator.beginAuthDeparture();
      final group = first.previewGroup;
      first.attributePreviewRelease(() {
        expect(relayWrites, 1);
        previewCalls++;
        throw previewError;
      });
      await expectLater(
        coordinator.prepare(first),
        throwsA(same(prepareError)),
      );
      first.release();
      final last = await queued;
      expect(last.previewGroup, same(group));
      expect((relayWrites, previewCalls), (0, 0));
      expect(
        logs.where((line) => line.contains('stage=local_departure_release')),
        isEmpty,
      );
      last.attributePreviewRelease(
        () => fail('Repeated preparation replaced the first right'),
      );
      await expectLater(coordinator.prepare(last), throwsA(same(prepareError)));
      last.release();
      last.release();
      expect((relayWrites, previewCalls), (1, 1));
      final pair = _expectLocalReleasePair(
        logs,
        caseId: 'preview release throw',
        outcome: 'failed',
        reason: 'preview_rearm_threw',
        sentinels: [prepareError.message, previewError.message],
      );
      final next = await coordinator.beginAuthDeparture();
      expect(next.previewGroup, isNot(same(group)));
      next.release();
      expect(
        logs.where((line) => line.contains('stage=local_departure_release')),
        pair,
      );
    },
  );

  test('B1-a matrix 04 reuses an independently populated marker', () async {
    const caseId = '04/prepared-marker';
    final coordinator = AuthDepartureCoordinator();
    final logs = captureServiceFailureLogs();
    final scope = Object();
    var guardRuns = 0;
    var fences = 0;
    var releaseCalls = 0;
    await coordinator.bind(
      owner: Object(),
      preparationScope: scope,
      prepare: () async => guardRuns++,
      fence: () => fences++,
      captureLocalRelease: () => () {
        releaseCalls++;
        return AuthDepartureLocalReleaseDecision.releasedRelayOnly;
      },
    );
    await coordinator.prepare();
    expect((guardRuns, fences, releaseCalls), (1, 0, 0));
    // ignore: avoid_print, Content-free trial control marker.
    print('B1-CONTROL $caseId');

    final lease = await coordinator.beginAuthDeparture();
    await coordinator.prepare(lease);
    lease.release();
    expect(
      (guardRuns, fences, releaseCalls),
      (1, 1, 0),
      reason:
          'B1-PRODUCT $caseId the group fences once and reuses the populated marker without reopening',
    );
    expect(
      logs.where((line) => line.contains('stage=local_departure_release')),
      isEmpty,
      reason: 'B1-PRODUCT $caseId marker reuse emits no local release decision',
    );
    await coordinator.prepare();
    expect(
      guardRuns,
      1,
      reason: 'B1-PRODUCT $caseId release preserves the reusable marker',
    );
  });

  for (final writeFirst in [false, true]) {
    final variant = writeFirst ? 'after-write' : 'before-write';
    test('B1-a matrix 07 callback throws $variant and is spent once', () async {
      final caseId = '07/$variant';
      final coordinator = AuthDepartureCoordinator();
      final logs = captureServiceFailureLogs();
      final preparationFailure = StateError('synthetic preparation failure');
      final releaseFailure = StateError('synthetic release failure');
      var managementOpen = true;
      var pushOpen = true;
      var callbackCalls = 0;
      var managementWrites = 0;
      var pushWrites = 0;
      var throwOnRelease = false;
      void writeManagement() {
        managementOpen = true;
        managementWrites++;
      }

      void writePush() {
        pushOpen = true;
        pushWrites++;
      }

      await coordinator.bind(
        owner: Object(),
        prepare: () async => throw preparationFailure,
        fence: () {
          managementOpen = false;
          pushOpen = false;
        },
        captureLocalRelease: () => () {
          callbackCalls++;
          if (throwOnRelease && !writeFirst) throw releaseFailure;
          writeManagement();
          if (throwOnRelease) throw releaseFailure;
          writePush();
          return AuthDepartureLocalReleaseDecision.releasedRelayOnly;
        },
      );

      final control = await coordinator.beginAuthDeparture();
      await expectLater(
        coordinator.prepare(control),
        throwsA(same(preparationFailure)),
      );
      control.release();
      expect((callbackCalls, managementWrites, pushWrites), (1, 1, 1));
      expect((managementOpen, pushOpen), (true, true));
      _expectLocalReleasePair(
        logs,
        caseId: caseId,
        outcome: 'ok',
        reason: 'released_relay_only',
        sentinels: [preparationFailure.message, releaseFailure.message],
      );
      debugPrint('B1-CONTROL $caseId');

      logs.clear();
      throwOnRelease = true;
      final lease = await coordinator.beginAuthDeparture();
      await expectLater(
        coordinator.prepare(lease),
        throwsA(same(preparationFailure)),
        reason:
            'B1-PRODUCT $caseId the original preparation exception is preserved',
      );
      lease.release();
      expect(
        (managementOpen, pushOpen, callbackCalls, managementWrites, pushWrites),
        (writeFirst, false, 2, writeFirst ? 2 : 1, 1),
        reason:
            'B1-PRODUCT $caseId preserves exactly the local writes completed before the throw',
      );
      final pair = _expectLocalReleasePair(
        logs,
        caseId: caseId,
        outcome: 'failed',
        reason: 'relay_release_threw',
        sentinels: [preparationFailure.message, releaseFailure.message],
      );

      lease.release();
      expect(
        (callbackCalls, managementWrites, pushWrites),
        (2, writeFirst ? 2 : 1, 1),
        reason:
            'B1-PRODUCT $caseId duplicate release repeats neither decision nor writes',
      );
      final next = await coordinator.beginAuthDeparture().timeout(
        const Duration(seconds: 10),
      );
      expect(
        next,
        isNot(same(lease)),
        reason: 'B1-PRODUCT $caseId the next grant is admitted',
      );
      next.release();
      expect(
        logs.where((line) => line.contains('stage=local_departure_release')),
        pair,
        reason:
            'B1-PRODUCT $caseId duplicate release and the next grant emit no extra decision',
      );
    });
  }

  test('concurrent departure preparation shares one guard run', () async {
    final coordinator = AuthDepartureCoordinator();
    final release = Completer<void>();
    var guardRuns = 0;
    await coordinator.bind(
      owner: Object(),
      prepare: () {
        guardRuns++;
        return release.future;
      },
    );

    final first = coordinator.prepare();
    final second = coordinator.prepare();

    expect(guardRuns, 1);
    release.complete();
    await Future.wait([first, second]);
    expect(guardRuns, 1);
  });

  test('a guard failure is visible and the next call retries', () async {
    final coordinator = AuthDepartureCoordinator();
    var attempts = 0;
    await coordinator.bind(
      owner: Object(),
      prepare: () async {
        attempts++;
        if (attempts == 1) throw StateError('relay unavailable');
      },
    );

    await expectLater(coordinator.prepare(), throwsStateError);
    await coordinator.prepare();

    expect(attempts, 2);
  });

  test('completed preparation stays latched until resume', () async {
    final coordinator = AuthDepartureCoordinator();
    var guardRuns = 0;
    await coordinator.bind(
      owner: Object(),
      prepare: () async => guardRuns++,
      resume: () async {},
    );

    final resumeHandle = await coordinator.prepareReversible();
    expect(guardRuns, 1);

    await resumeHandle!.resume();
    await coordinator.prepare();
    expect(guardRuns, 2);
  });

  test('an old owner cannot unbind a newer departure guard', () async {
    final coordinator = AuthDepartureCoordinator();
    final oldOwner = Object();
    final newOwner = Object();
    var preparedBy = '';
    await coordinator.bind(
      owner: oldOwner,
      prepare: () async => preparedBy = 'old',
    );
    await coordinator.bind(
      owner: newOwner,
      prepare: () async => preparedBy = 'new',
    );

    coordinator.unbind(oldOwner);
    await coordinator.prepare();
    expect(preparedBy, 'new');
  });

  test('departure in a binding gap still uses the detached guard', () async {
    final coordinator = AuthDepartureCoordinator();
    final owner = Object();
    final scope = Object();
    var guardRuns = 0;
    await coordinator.bind(
      owner: owner,
      preparationScope: scope,
      prepare: () async => guardRuns++,
    );

    coordinator.unbind(owner);
    await coordinator.prepare();

    expect(guardRuns, 1);
  });

  test('a replacement binding waits for active preparation', () async {
    final coordinator = AuthDepartureCoordinator();
    final scope = Object();
    final oldOwner = Object();
    final newOwner = Object();
    final guardStarted = Completer<void>();
    final allowGuard = Completer<void>();
    await coordinator.bind(
      owner: oldOwner,
      preparationScope: scope,
      prepare: () async {
        guardStarted.complete();
        await allowGuard.future;
      },
    );

    final preparation = coordinator.prepare();
    await guardStarted.future;
    coordinator.unbind(oldOwner);
    var replacementReady = false;
    final binding = coordinator
        .bind(owner: newOwner, preparationScope: scope, prepare: () async {})
        .then((_) => replacementReady = true);
    await Future<void>.delayed(Duration.zero);

    expect(replacementReady, isFalse);
    allowGuard.complete();
    await Future.wait([preparation, binding]);
    expect(replacementReady, isTrue);
  });

  test('a newer preparation invalidates an older resume handle', () async {
    final coordinator = AuthDepartureCoordinator();
    var resumes = 0;
    await coordinator.bind(
      owner: Object(),
      prepare: () async {},
      resume: () async => resumes++,
    );

    final oldHandle = await coordinator.prepareReversible();
    await coordinator.prepare();
    await oldHandle!.resume();

    expect(resumes, 0);
  });

  test('active preparation never moves to a different scope', () async {
    final coordinator = AuthDepartureCoordinator();
    final oldScope = Object();
    final oldOwner = Object();
    final newScope = Object();
    final newOwner = Object();
    final oldGuardStarted = Completer<void>();
    final allowOldGuard = Completer<void>();
    var newGuardRuns = 0;
    await coordinator.bind(
      owner: oldOwner,
      preparationScope: oldScope,
      prepare: () async {
        oldGuardStarted.complete();
        await allowOldGuard.future;
      },
    );

    final oldPreparation = coordinator.prepare();
    await oldGuardStarted.future;
    coordinator.unbind(oldOwner);
    final newBinding = coordinator.bind(
      owner: newOwner,
      preparationScope: newScope,
      prepare: () async => newGuardRuns++,
    );
    allowOldGuard.complete();
    await Future.wait([oldPreparation, newBinding]);

    expect(newGuardRuns, 0);
    await coordinator.prepare();
    expect(newGuardRuns, 1);
  });

  test('cleanup queued behind resume stays on its captured scope', () async {
    final coordinator = AuthDepartureCoordinator();
    final accountA = Object();
    final accountB = Object();
    final ownerA = Object();
    final ownerB = Object();
    final resumeStarted = Completer<void>();
    final allowResume = Completer<void>();
    var accountAGuards = 0;
    var accountBGuards = 0;
    await coordinator.bind(
      owner: ownerA,
      preparationScope: accountA,
      prepare: () async => accountAGuards++,
      resume: () async {
        resumeStarted.complete();
        await allowResume.future;
      },
    );
    final resumeHandle = await coordinator.prepareReversible();

    final resume = resumeHandle!.resume();
    await resumeStarted.future;
    final queuedCleanup = coordinator.prepare();
    unawaited(
      coordinator.bind(
        owner: ownerB,
        preparationScope: accountB,
        prepare: () async => accountBGuards++,
      ),
    );
    allowResume.complete();
    await Future.wait([resume, queuedCleanup]);

    expect(accountAGuards, 2);
    expect(accountBGuards, 0);
  });

  test('a late old-account resume cannot reopen a newer cleanup', () async {
    final coordinator = AuthDepartureCoordinator();
    final accountA = Object();
    final accountB = Object();
    var accountBResumes = 0;
    await coordinator.bind(
      owner: Object(),
      preparationScope: accountA,
      prepare: () async {},
      resume: () async {},
    );
    final oldHandle = await coordinator.prepareReversible();
    await coordinator.bind(
      owner: Object(),
      preparationScope: accountB,
      prepare: () async {},
      resume: () async => accountBResumes++,
    );
    await coordinator.prepare();

    await oldHandle!.resume();

    expect(accountBResumes, 0);
  });

  test('only the current owner can resume a prepared departure', () async {
    final coordinator = AuthDepartureCoordinator();
    final oldOwner = Object();
    final newOwner = Object();
    var resumedBy = '';
    await coordinator.bind(
      owner: oldOwner,
      prepare: () async {},
      resume: () async => resumedBy = 'old',
    );
    await coordinator.bind(
      owner: newOwner,
      prepare: () async {},
      resume: () async => resumedBy = 'new',
    );

    coordinator.unbind(oldOwner);
    final resumeHandle = await coordinator.prepareReversible();
    await resumeHandle!.resume();

    expect(resumedBy, 'new');
  });

  test('completed preparation follows a same-scope binding rebuild', () async {
    final coordinator = AuthDepartureCoordinator();
    final scope = Object();
    final oldOwner = Object();
    final newOwner = Object();
    var guardRuns = 0;
    var resumedBy = '';
    await coordinator.bind(
      owner: oldOwner,
      preparationScope: scope,
      prepare: () async => guardRuns++,
      resume: () async => resumedBy = 'old',
    );

    final resumeHandle = await coordinator.prepareReversible();
    coordinator.unbind(oldOwner);
    await coordinator.bind(
      owner: newOwner,
      preparationScope: scope,
      prepare: () async => guardRuns++,
      resume: () async => resumedBy = 'new',
    );
    await resumeHandle!.resume();

    expect(guardRuns, 1);
    expect(resumedBy, 'new');
  });

  test('resume in a binding gap follows the same-scope replacement', () async {
    final coordinator = AuthDepartureCoordinator();
    final scope = Object();
    final oldOwner = Object();
    final newOwner = Object();
    var oldResumes = 0;
    var newResumes = 0;
    var guardRuns = 0;
    await coordinator.bind(
      owner: oldOwner,
      preparationScope: scope,
      prepare: () async => guardRuns++,
      resume: () async => oldResumes++,
    );

    final resumeHandle = await coordinator.prepareReversible();
    coordinator.unbind(oldOwner);
    await resumeHandle!.resume();
    expect(oldResumes, 0);

    await coordinator.bind(
      owner: newOwner,
      preparationScope: scope,
      prepare: () async => guardRuns++,
      resume: () async => newResumes++,
    );

    expect(newResumes, 1);
    await coordinator.prepare();
    expect(guardRuns, 2);
  });

  test('a new preparation cancels a restart queued in a binding gap', () async {
    final coordinator = AuthDepartureCoordinator();
    final scope = Object();
    final oldOwner = Object();
    final newOwner = Object();
    var newResumes = 0;
    await coordinator.bind(
      owner: oldOwner,
      preparationScope: scope,
      prepare: () async {},
      resume: () async {},
    );

    final resumeHandle = await coordinator.prepareReversible();
    coordinator.unbind(oldOwner);
    await resumeHandle!.resume();
    await coordinator.prepare();
    await coordinator.bind(
      owner: newOwner,
      preparationScope: scope,
      prepare: () async {},
      resume: () async => newResumes++,
    );

    expect(newResumes, 0);
  });

  test('a different preparation scope must run its own guard', () async {
    final coordinator = AuthDepartureCoordinator();
    final oldOwner = Object();
    final newOwner = Object();
    var guardRuns = 0;
    await coordinator.bind(
      owner: oldOwner,
      preparationScope: Object(),
      prepare: () async => guardRuns++,
    );
    await coordinator.prepare();
    coordinator.unbind(oldOwner);
    await coordinator.bind(
      owner: newOwner,
      preparationScope: Object(),
      prepare: () async => guardRuns++,
    );

    await coordinator.prepare();

    expect(guardRuns, 2);
  });

  test('account replacement lease survives consumer reconstruction', () {
    final coordinator = AuthDepartureCoordinator();

    final first = coordinator.tryBeginAccountReplacement();
    final overlapping = coordinator.tryBeginAccountReplacement();

    expect(first, isNotNull);
    expect(overlapping, isNull);
    first!.release();
    final next = coordinator.tryBeginAccountReplacement();
    expect(next, isNotNull);
    next!.release();
  });

  test('departure waits for replacement and excludes newer sign-ins', () async {
    final coordinator = AuthDepartureCoordinator();
    final replacement = coordinator.tryBeginAccountReplacement();
    expect(replacement, isNotNull);

    var departureStarted = false;
    final waitingDeparture = coordinator.beginAuthDeparture().then((lease) {
      departureStarted = true;
      return lease;
    });
    await Future<void>.delayed(Duration.zero);
    expect(departureStarted, isFalse);

    replacement!.release();
    expect(coordinator.tryBeginAccountReplacement(), isNull);
    final departure = await waitingDeparture;
    expect(departureStarted, isTrue);
    expect(coordinator.tryBeginAccountReplacement(), isNull);

    departure.release();
    final nextReplacement = coordinator.tryBeginAccountReplacement();
    expect(nextReplacement, isNotNull);
    nextReplacement!.release();
  });

  test('deliberate departures run one at a time', () async {
    final coordinator = AuthDepartureCoordinator();
    final first = await coordinator.beginAuthDeparture();
    var secondStarted = false;
    final waitingSecond = coordinator.beginAuthDeparture().then((lease) {
      secondStarted = true;
      return lease;
    });
    await Future<void>.delayed(Duration.zero);
    expect(secondStarted, isFalse);

    first.release();
    final second = await waitingSecond;
    expect(secondStarted, isTrue);
    second.release();
  });

  test('a pending departure fences each replacement binding', () async {
    final coordinator = AuthDepartureCoordinator();
    final replacement = coordinator.tryBeginAccountReplacement();
    var accountAFences = 0;
    await coordinator.bind(
      owner: Object(),
      preparationScope: Object(),
      prepare: () async {},
      fence: () => accountAFences++,
    );

    final waitingDeparture = coordinator.beginAuthDeparture();
    expect(accountAFences, 1);
    var accountBFences = 0;
    await coordinator.bind(
      owner: Object(),
      preparationScope: Object(),
      prepare: () async {},
      fence: () => accountBFences++,
    );
    expect(accountBFences, 1);

    replacement!.release();
    final departure = await waitingDeparture;
    departure.release();
  });

  test('a pending departure suppresses a failed sign-in restart', () async {
    final coordinator = AuthDepartureCoordinator();
    final replacement = coordinator.tryBeginAccountReplacement();
    var resumes = 0;
    await coordinator.bind(
      owner: Object(),
      prepare: () async {},
      resume: () async => resumes++,
    );
    final handle = await coordinator.prepareReversible();

    final waitingDeparture = coordinator.beginAuthDeparture();
    await handle!.resume();
    expect(resumes, 0);

    replacement!.release();
    final departure = await waitingDeparture;
    departure.release();
  });

  test(
    'identity followers hold replacement candidates and reconcile once',
    () async {
      final coordinator = AuthDepartureCoordinator();
      final source = StreamController<String?>();
      String? sdkUser;
      final followed = <String?>[];
      final subscription = coordinator
          .deferDuringAccountReplacement(
            source.stream,
            currentUserId: () => sdkUser,
          )
          .listen(followed.add);
      addTearDown(() async {
        await subscription.cancel();
        await source.close();
      });

      source.add(null);
      await pumpEventQueue();
      expect(followed, [null]);

      final replacement = coordinator.tryBeginAccountReplacement()!;
      expect(coordinator.isAccountReplacementActive, isTrue);
      sdkUser = 'candidate';
      source.add('candidate');
      sdkUser = null;
      source.add(null);
      await pumpEventQueue();
      expect(followed, [null]);

      sdkUser = 'adopted';
      replacement.release();
      await pumpEventQueue();
      expect(coordinator.isAccountReplacementActive, isFalse);
      expect(followed, [null, 'adopted']);

      // A deliberate departure keeps following raw events immediately.
      final departure = await coordinator.beginAuthDeparture();
      source.add(null);
      await pumpEventQueue();
      departure.release();
      await pumpEventQueue();
      expect(followed, [null, 'adopted', null]);
    },
  );

  test(
    'startup follower reconciles a release back to the pre-lease identity',
    () async {
      final logs = captureServiceFailureLogs();
      final coordinator = AuthDepartureCoordinator();
      final auth = GoTrueClient(
        url: 'https://fixture.invalid/auth/v1',
        autoRefreshToken: false,
        flowType: AuthFlowType.implicit,
        httpClient: MockClient(
          (request) async => throw StateError('Unexpected fixture request'),
        ),
      );
      addTearDown(auth.dispose);
      final hooks = _CutoverHooks();
      final engine = RecordingBrowserProfileEngine();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: engine),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _IdentityStore(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _ConfirmationStore(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(hooks),
        ],
      );
      addTearDown(container.dispose);
      final prior = LocalDataIdentity.authenticated('prior');
      final candidate = LocalDataIdentity.authenticated('candidate');
      container.read(localDataIdentityProvider.notifier).setForTesting(prior);
      final partition = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      await auth.setInitialSession(_sessionJson('prior'));
      coordinator.followAuthenticatedIdentity(partition, auth);
      await pumpEventQueue();
      expect(hooks.rebuilds, isEmpty);

      final lease = coordinator.tryBeginAccountReplacement()!;
      await auth.setInitialSession(_sessionJson('candidate'));
      // The replacement cuts over itself, under its own lease.
      final adopted = await partition.switchTo(
        candidate,
        isCurrent: () => lease.isActive,
      );
      expect(adopted.isReady, isTrue);
      // Refused: the SDK goes back to the prior session and the rollback's
      // own cutover fails once, leaving the candidate's partition blocked.
      await auth.setInitialSession(_sessionJson('prior'));
      hooks.failNextClose = true;
      final rollback = await partition.switchTo(
        prior,
        isCurrent: () => lease.isActive,
      );
      expect(rollback.isReady, isFalse);
      expect(rollback.activeIdentity, candidate);

      lease.release();
      for (var i = 0; i < 10; i++) {
        await pumpEventQueue();
      }
      final settled = container.read(localDataPartitionControllerProvider);
      expect(settled.isReady, isTrue);
      expect(settled.activeIdentity, prior);
      expect(hooks.rebuilds, ['candidate', 'prior']);
      expect(engine.erasures, 2);
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.local_data_client.observed'),
            contains('phase=identity_change_reconciled'),
            contains('signedIn=true'),
          ),
        ),
      );
    },
  );
}

List<String> _expectLocalReleasePair(
  List<String> logs, {
  required String caseId,
  required String outcome,
  required String reason,
  required List<String> sentinels,
}) {
  final pair = logs
      .where((line) => line.contains('stage=local_departure_release'))
      .toList();
  expect(
    pair,
    hasLength(2),
    reason: 'B1-PRODUCT $caseId emits one registered $outcome decision pair',
  );
  final started = _releaseFields(pair.first, terminal: false, failed: false);
  final finished = _releaseFields(
    pair.last,
    terminal: true,
    failed: outcome == 'failed',
  );
  expect(started['event'], 'sync.authentication.started');
  expect(finished['event'], 'sync.authentication.$outcome');
  expect(finished['reason'], reason);
  if (outcome == 'failed') {
    expect(finished['errorCode'], 'sync_auth_unexpected_exception');
  }
  expect(
    [
      started['operationId'],
      finished['operationId'],
      int.tryParse(finished['elapsedMs']!),
    ],
    [matches(r'^\d+$'), started['operationId'], inInclusiveRange(0, 10000)],
    reason: 'B1-PRODUCT $caseId pairs both events with a bounded duration',
  );
  expect(finished['elapsedMs'], matches(r'^\d+$'));
  for (final sentinel in sentinels) {
    expect(
      pair.join('\n'),
      isNot(contains(sentinel)),
      reason: 'B1-PRODUCT $caseId omits synthetic failure messages',
    );
  }
  return pair;
}

Map<String, String> _releaseFields(
  String line, {
  required bool terminal,
  required bool failed,
}) {
  final envelope = RegExp(
    r'^\[[^\]\r\n]+\] +[A-Z]+ +\[[A-Z]+\] ((?:[a-zA-Z][a-zA-Z0-9]*=[^\s=]+ ?)+)$',
  ).firstMatch(line);
  expect(envelope, isNotNull);
  final fields = envelope!.group(1)!.split(' ');
  expect(fields, contains('stage=local_departure_release'));
  expect(
    fields.map((field) => field.split('=').first),
    unorderedEquals([
      'event',
      'stage',
      'operationId',
      if (terminal) ...['reason', 'elapsedMs'],
      if (failed) 'errorCode',
    ]),
  );
  return {
    for (final field in fields) field.split('=').first: field.split('=').last,
  };
}
