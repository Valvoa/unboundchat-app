// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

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
import '../../../helpers/staged_sync_encryption.dart';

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
        final auth = MockSyncAuthService();
        final storage = MockSecureStorageService();
        final encryption = StagedSyncEncryption();
        final salt = Uint8List.fromList(List.filled(16, 7));
        final raw = jsonEncode({
          'version': 1,
          'email': 'fixture@anon.unboundchat.app',
          'password': 'fixture-password',
          'salt': base64Encode(salt),
        });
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
        when(
          () => storage.readPendingAnonymousAccountSetup(),
        ).thenAnswer((_) async => raw);
        when(
          () => storage.deletePendingAnonymousAccountSetup(),
        ).thenAnswer((_) async {});
        when(() => auth.isAuthenticated).thenReturn(true);
        when(() => auth.isAnonymousAccount).thenReturn(true);
        when(() => auth.userEmail).thenReturn('fixture@anon.unboundchat.app');
        when(() => auth.userId).thenReturn('fixture-user');
        final identityOperation = auth.stubEncryptionIdentityOperation(
          owner: 'fixture-user',
          hasPendingJournal: hasPending,
        );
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
          () => auth.isArgon2idSyncWriteEnabled(),
        ).thenAnswer((_) async => false);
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
        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            secureStorageProvider.overrideWithValue(storage),
            syncEncryptionProvider.overrideWith(() => encryption),
          ],
        );
        addTearDown(container.dispose);
        final controller = container.read(settingsSyncControllerProvider);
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
        final auth = MockSyncAuthService();
        final storage = MockSecureStorageService();
        final sync = MockSyncService();
        final encryption = StagedSyncEncryption();
        when(() => sync.verifyPassphrase()).thenAnswer((_) async => !rejected);
        final salt = Uint8List.fromList(List.filled(16, 7));
        final raw = jsonEncode({
          'version': 1,
          'email': 'fixture@anon.unboundchat.app',
          'password': 'fixture-password',
          'salt': base64Encode(salt),
        });
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(
          () => storage.readPendingAnonymousAccountSetup(),
        ).thenAnswer((_) async => raw);
        when(
          () => storage.deletePendingAnonymousAccountSetup(),
        ).thenAnswer((_) async {});
        when(() => auth.isAuthenticated).thenReturn(true);
        when(() => auth.isAnonymousAccount).thenReturn(true);
        when(() => auth.userEmail).thenReturn('fixture@anon.unboundchat.app');
        when(() => auth.userId).thenReturn('fixture-user');
        final identityOperation = auth.stubEncryptionIdentityOperation(
          owner: 'fixture-user',
          hasPendingJournal: hasPending,
        );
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
          () => auth.isArgon2idSyncWriteEnabled(),
        ).thenAnswer((_) async => false);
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
        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            secureStorageProvider.overrideWithValue(storage),
            syncEncryptionProvider.overrideWith(() => encryption),
            syncServiceProvider.overrideWithValue(sync),
          ],
        );
        addTearDown(container.dispose);
        final controller = container.read(settingsSyncControllerProvider);
        final resume = controller.resumePendingAnonymousEncryptionSetup();
        final repeatedResume = rejected
            ? null
            : controller.resumePendingAnonymousEncryptionSetup();
        if (rejected) {
          await expectLater(resume, throwsA(isA<Exception>()));
          verifyNever(() => storage.deletePendingAnonymousAccountSetup());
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
          if (hasPending) {
            verify(
              () => auth.retryPendingEncryptionIdentity(
                operation: identityOperation,
              ),
            ).called(1);
          } else {
            verify(() => sync.verifyPassphrase()).called(1);
            expect(encryption.password, 'fixture-password');
          }
          verify(() => storage.deletePendingAnonymousAccountSetup()).called(1);
        }
      },
    );
  }
}
