// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/mock_services.dart' hide MockSecureStorageService;
import '../../../helpers/settings_account_authority.dart';
import '../../../helpers/sync_switch_on.dart';

void main() {
  // This staged account belongs to production, independently of test defines.
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  test('malformed setup has one content-free terminal report', () async {
    final auth = MockSyncAuthService();
    when(() => auth.isAuthenticated).thenReturn(true);
    auth.stubEncryptionIdentityOperation(owner: 'fixture-user');
    final storage = MockSecureStorageService();
    when(
      () => storage.readPendingAnonymousAccountSetup(),
    ).thenAnswer((_) async => 'private-invalid-journal');
    when(
      () => storage.deletePendingAnonymousAccountSetup(),
    ).thenAnswer((_) async {});
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final container = ProviderContainer(
      overrides: [
        syncAuthProvider.overrideWithValue(auth),
        secureStorageProvider.overrideWithValue(storage),
      ],
    );
    addTearDown(container.dispose);
    await expectLater(
      container
          .read(settingsSyncControllerProvider)
          .resumePendingAnonymousEncryptionSetup(),
      throwsA(isA<FailureDiagnostic>()),
    );
    final failed = lines.where(
      (l) => l.contains('event=settings.pending_anonymous_setup.failed'),
    );
    expect(failed, hasLength(1));
    expect(failed.single, contains('denialReason=unknown'));
    expect(lines.join('\n'), isNot(contains('private-invalid-journal')));
    verify(() => storage.deletePendingAnonymousAccountSetup()).called(1);
  });

  for (final reason in ['entitlement', 'client_upgrade', 'unclassified']) {
    for (final hasPending in [true, false]) {
      test('typed $reason resume reports once, staged=$hasPending', () async {
        final fixture = StagedAnonymousAccount(pending: hasPending);
        final auth = fixture.auth;
        final storage = fixture.storage;
        final salt = fixture.salt;
        final identityOperation = fixture.operation;
        final denial = SyncEncryptionIdentityDenied(
          reason,
          reason == 'client_upgrade'
              ? SyncAuthService.syncServerWriteDeniedErrorCode
              : SyncAuthService.syncRequiresSubscriptionErrorCode,
        );
        var allowed = false;
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(() => auth.getStoredSalt()).thenAnswer((_) async => null);
        when(
          () => auth.getPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer(
          (_) async => hasPending
              ? (
                  salt: salt,
                  verifierCiphertext: 'private-verifier',
                  verifierNonce: 'private-nonce',
                )
              : null,
        );
        // StagedSyncEncryption accepts this staged passphrase; ciphertext is synthetic.
        when(
          () =>
              auth.retryPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer((_) async {
          if (!allowed) throw denial;
          return null;
        });
        when(
          () => auth.storeEncryptionIdentity(
            operation: identityOperation,
            salt: salt,
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
          ),
        ).thenAnswer((_) async {
          if (!allowed) throw denial;
          return null;
        });
        final controller = fixture.controller;
        final matcher = throwsA(
          isA<FailureDiagnostic>()
              .having(
                (e) => e.errorCode,
                'code',
                AppErrorCode.syncCloudPermissionDenied,
              )
              .having((e) => e.cause, 'typed cause', same(denial)),
        );
        await Future.wait([
          expectLater(
            controller.resumePendingAnonymousEncryptionSetup(),
            matcher,
          ),
          expectLater(
            controller.resumePendingAnonymousEncryptionSetup(),
            matcher,
          ),
        ]);
        verifyNever(() => storage.deletePendingAnonymousAccountSetup());
        verifyNever(() => auth.setSyncEnabled(any()));
        final failed = lines
            .where(
              (l) =>
                  l.contains('event=settings.pending_anonymous_setup.failed'),
            )
            .toList();
        expect(failed, hasLength(1));
        expect(failed.single, contains('denialReason=$reason'));
        expect(
          failed.single,
          contains('errorCode=sync_cloud_permission_denied'),
        );
        expect(failed.single, contains('elapsedMs='));
        final started = lines.singleWhere(
          (l) => l.contains('event=settings.pending_anonymous_setup.started'),
        );
        final operation = RegExp(
          r'operationId=([^ ]+)',
        ).firstMatch(started)!.group(0)!;
        expect(failed.single, contains(operation));
        for (final secret in [
          'fixture-password',
          'fixture@anon.unboundchat.app',
          'private-verifier',
          'private-nonce',
          base64Encode(salt),
        ]) {
          expect(lines.join('\n'), isNot(contains(secret)));
        }
        final manualFeedback = hasPending
            ? await controller.resumePendingEncryptionIdentity(
                'fixture-password',
              )
            : await controller.initializeAndStoreEncryptionIdentity(
                'fixture-password',
                salt: salt,
              );
        expect(manualFeedback, denial.feedbackCode);
        final manualFailures = lines.where(
          (line) => line.contains('event=sync.encryption_identity.blocked'),
        );
        expect(manualFailures, hasLength(1));
        expect(manualFailures.single, contains('denialReason=$reason'));
        expect(
          manualFailures.single,
          contains('errorCode=sync_cloud_permission_denied'),
        );
        allowed = true;
        expect(
          await controller.resumePendingAnonymousEncryptionSetup(),
          isTrue,
        );
        verify(() => storage.deletePendingAnonymousAccountSetup()).called(1);
        expect(await auth.isSyncEnabled(), isTrue);
        expect(
          lines.where(
            (l) => l.contains('event=settings.pending_anonymous_setup.failed'),
          ),
          hasLength(1),
        );
      });
    }
  }

  for (final (rejected, committed, hasPending) in [
    (false, false, true),
    (true, false, true),
    (false, true, true),
    (false, true, false),
    (true, true, false),
  ]) {
    test(
      'anonymous resume reuses staged tuple, rejected=$rejected committed=$committed pending=$hasPending',
      () async {
        final fixture = StagedAnonymousAccount(pending: hasPending);
        final auth = fixture.auth;
        final storage = fixture.storage;
        final salt = fixture.salt;
        final identityOperation = fixture.operation;
        final sync = fixture.sync;
        when(sync.verifyPassphrase).thenAnswer((_) async => !rejected);
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(
          () => auth.getStoredSalt(),
        ).thenAnswer((_) async => committed ? salt : null);
        when(
          () => auth.getPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer(
          (_) async => hasPending
              ? (
                  salt: salt,
                  verifierCiphertext: 'original-verifier',
                  verifierNonce: 'original-nonce',
                )
              : null,
        );
        when(
          () =>
              auth.retryPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer((_) async => rejected ? 'confirmation pending' : null);
        when(
          () => auth.storeEncryptionIdentity(
            operation: identityOperation,
            salt: salt,
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
          ),
        ).thenAnswer(
          (_) async => 'A previous encryption setup is awaiting confirmation',
        );
        final controller = fixture.controller;
        final resume = controller.resumePendingAnonymousEncryptionSetup();
        final repeatedResume = rejected
            ? null
            : controller.resumePendingAnonymousEncryptionSetup();
        if (rejected) {
          await expectLater(resume, throwsA(isA<Exception>()));
          verifyNever(() => storage.deletePendingAnonymousAccountSetup());
          verifyNever(() => auth.setSyncEnabled(any()));
          expect(
            lines,
            contains(
              allOf(
                contains('event=settings.pending_anonymous_setup.failed'),
                contains('errorCode=pending_identity_action_resume_failed'),
                contains('errorRuntimeType='),
              ),
            ),
          );
        } else {
          expect(await resume, isTrue);
          expect(await repeatedResume!, isTrue);
          verifyNever(auth.resetFailedDecryptionAttempts);
          if (hasPending) {
            verify(
              () => auth.retryPendingEncryptionIdentity(
                operation: identityOperation,
              ),
            ).called(1);
          } else {
            verify(() => sync.verifyPassphrase()).called(1);
            expect(fixture.encryption.password, 'fixture-password');
          }
          verify(() => storage.deletePendingAnonymousAccountSetup()).called(1);
          expect(await auth.isSyncEnabled(), isTrue);
          verifyInOrder([
            () => auth.setSyncEnabled(true),
            auth.markReady,
            sync.subscribeToRealtimeUpdates,
            sync.sync,
          ]);
        }
      },
    );
  }

  test(
    'waiting device verifies the identity already created from the same words',
    () async {
      final waiting = StagedAnonymousAccount(syncChosen: false);
      final recovered = StagedAnonymousAccount();
      var writes = 0;
      for (final device in [waiting, recovered]) {
        final auth = device.auth;
        when(
          auth.getStoredSalt,
        ).thenAnswer((_) async => writes == 0 ? null : recovered.salt);
        when(
          () => auth.storeEncryptionIdentity(
            operation: device.operation,
            salt: device.salt,
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
          ),
        ).thenAnswer((_) async {
          writes++;
          return null;
        });
      }
      expect(
        await recovered.controller.resumePendingAnonymousEncryptionSetup(),
        isTrue,
      );
      expect(writes, 1);
      expect(
        await waiting.controller.resumePendingAnonymousEncryptionSetup(),
        isTrue,
      );
      expect(waiting.salt, recovered.salt);
      expect(waiting.encryption.password, recovered.encryption.password);
      expect(writes, 1);
      verifyInOrder([
        waiting.sync.verifyPassphrase,
        waiting.storage.deletePendingAnonymousAccountSetup,
      ]);
      verify(recovered.storage.deletePendingAnonymousAccountSetup).called(1);
      verify(recovered.sync.sync).called(1);
      verifyNever(waiting.sync.sync);
    },
  );

  for (final choice in [null, false]) {
    test(
      'unchosen setup stores off before installing the key, choice=$choice',
      () async {
        final fixture = StagedAnonymousAccount(syncChosen: choice);
        when(fixture.sync.verifyPassphrase).thenAnswer((_) async {
          expect(await fixture.auth.readSyncEnabledRaw(), 'false');
          return true;
        });
        expect(
          await fixture.controller.resumePendingAnonymousEncryptionSetup(),
          isTrue,
        );
        expect(fixture.encryption.password, isNotNull);
        verifyInOrder([
          () => fixture.auth.setSyncEnabled(false),
          fixture.sync.verifyPassphrase,
          fixture.storage.deletePendingAnonymousAccountSetup,
        ]);
        verifyNever(fixture.sync.subscribeToRealtimeUpdates);
        verifyNever(fixture.sync.sync);
      },
    );
  }

  test(
    'an old unfinished setup closes sync before a failed salt lookup',
    () async {
      final fixture = StagedAnonymousAccount(syncChosen: null);
      when(fixture.auth.getStoredSalt).thenThrow(StateError('offline'));
      await expectLater(
        fixture.controller.resumePendingAnonymousEncryptionSetup(),
        throwsA(isA<FailureDiagnostic>()),
      );
      expect(await fixture.auth.readSyncEnabledRaw(), 'false');
      verifyInOrder([
        () => fixture.auth.setSyncEnabled(false),
        fixture.auth.getStoredSalt,
      ]);
      verifyNever(fixture.storage.deletePendingAnonymousAccountSetup);
      verifyNever(fixture.sync.sync);
    },
  );

  test(
    'successful retry refreshes readiness without opening Cloud Sync',
    () async {
      var pending = true;
      late final StagedAnonymousAccount fixture;
      fixture = StagedAnonymousAccount(
        pending: true,
        syncChosen: false,
        overrides: [
          isSyncAuthenticatedProvider.overrideWithValue(true),
          isSyncEncryptionReadyProvider.overrideWith(
            (_) => fixture.encryption.password != null,
          ),
          hasSyncSaltProvider.overrideWith((_) async => !pending),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => pending,
          ),
        ],
      );
      final auth = fixture.auth;
      final operation = fixture.operation;
      when(auth.getStoredSalt).thenAnswer((_) async => null);
      when(
        () => auth.getPendingEncryptionIdentity(operation: operation),
      ).thenAnswer(
        (_) async => (
          salt: fixture.salt,
          verifierCiphertext: 'staged',
          verifierNonce: 'nonce',
        ),
      );
      var attempts = 0;
      when(
        () => auth.retryPendingEncryptionIdentity(operation: operation),
      ).thenAnswer((_) async {
        if (++attempts == 1) return 'offline';
        pending = false;
        return null;
      });
      final container = fixture.container;
      expect(await container.read(hasSyncSaltProvider.future), isFalse);
      expect(
        await container.read(hasPendingSyncEncryptionIdentityProvider.future),
        isTrue,
      );
      expect(container.read(isSyncReadyProvider), isFalse);
      final resume = fixture.controller.resumePendingAnonymousEncryptionSetup;
      await expectLater(resume(), throwsA(isA<FailureDiagnostic>()));
      expect(container.read(isSyncReadyProvider), isFalse);
      expect(await resume(), isTrue);
      await container.read(hasPendingSyncEncryptionIdentityProvider.future);
      expect(container.read(isSyncReadyProvider), isTrue);
      expect(await container.read(hasSyncSaltProvider.future), isTrue);
      expect(await auth.readSyncEnabledRaw(), 'false');
      verifyNever(fixture.sync.sync);
    },
  );

  test('an unchosen setup preserves an earlier Sync Now press', () async {
    final fixture = StagedAnonymousAccount(syncChosen: false);
    when(fixture.auth.readSyncEnabledRaw).thenAnswer((_) async => 'true');
    expect(
      await fixture.controller.resumePendingAnonymousEncryptionSetup(),
      isTrue,
    );
    verifyNever(() => fixture.auth.setSyncEnabled(any()));
    verify(fixture.sync.sync).called(1);
  });

  test('an older account without staged setup stays off at start', () async {
    final fixture = StagedAnonymousAccount();
    when(
      fixture.storage.readPendingAnonymousAccountSetup,
    ).thenAnswer((_) async => null);
    final controller = fixture.controller;
    expect(await controller.resumePendingAnonymousEncryptionSetup(), isFalse);
    verifyNever(() => fixture.auth.setSyncEnabled(any()));
    verifyNever(fixture.sync.sync);
  });

  test('setup respects an explicit device opt-out', () async {
    final fixture = StagedAnonymousAccount();
    when(fixture.auth.readSyncEnabledRaw).thenAnswer((_) async => 'false');
    final controller = fixture.controller;
    expect(await controller.resumePendingAnonymousEncryptionSetup(), isTrue);
    verifyNever(() => fixture.auth.setSyncEnabled(any()));
    verifyNever(fixture.sync.sync);
  });

  test(
    'restart after encryption commit retries unfinished activation',
    () async {
      final first = StagedAnonymousAccount();
      var journal = await first.storage.readPendingAnonymousAccountSetup();
      void bindJournal(StagedAnonymousAccount fixture) {
        when(
          fixture.storage.readPendingAnonymousAccountSetup,
        ).thenAnswer((_) async => journal);
        when(fixture.storage.deletePendingAnonymousAccountSetup).thenAnswer((
          _,
        ) async {
          journal = null;
        });
      }

      bindJournal(first);
      when(first.auth.readSyncEnabledRaw).thenThrow(StateError('interrupted'));
      await expectLater(
        first.controller.resumePendingAnonymousEncryptionSetup(),
        throwsA(isA<FailureDiagnostic>()),
      );
      verify(first.sync.verifyPassphrase).called(1);
      expect(await first.auth.isSyncEnabled(), isFalse);
      final restarted = StagedAnonymousAccount();
      bindJournal(restarted);
      expect(
        await restarted.controller.resumePendingAnonymousEncryptionSetup(),
        isTrue,
      );
      verifyInOrder([
        restarted.sync.verifyPassphrase,
        () => restarted.auth.setSyncEnabled(true),
        restarted.storage.deletePendingAnonymousAccountSetup,
      ]);
      verifyNever(restarted.auth.resetFailedDecryptionAttempts);
      expect(await restarted.auth.isSyncEnabled(), isTrue);
      expect(journal, isNull);
    },
  );

  test('account change stops activation', () async {
    final fixture = StagedAnonymousAccount();
    final auth = fixture.auth;
    final authority =
        auth.captureAccountOperationAuthority() as TestAccountAuthority;
    when(auth.readSyncEnabledRaw).thenAnswer((_) async {
      authority.current = false;
      return null;
    });
    await expectLater(
      fixture.controller.resumePendingAnonymousEncryptionSetup(),
      throwsA(isA<FailureDiagnostic>()),
    );
    verifyNever(() => fixture.auth.setSyncEnabled(any()));
    verifyNever(fixture.storage.deletePendingAnonymousAccountSetup);
    verifyNever(fixture.sync.sync);
  });
}
