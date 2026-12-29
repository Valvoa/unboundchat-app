// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart'
    show SyncUnlockState;

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/service_failure_logs.dart';
import '../_harness/scenario_harness.dart';

const _account = 'discard-owner';
const _journal = 'sync_pending_encryption_identity';
const _currentKey = 'sync_key_material_v2';
const _legacyKey = 'sync_derived_key';
const _salt = 'sync_key_salt';
const _pendingWipe = 'sync_pending_remote_wipe';
const _committedSalt = 'sync_encryption_salt';
const _generation = 'sync_reset_generation';
const _syncEnabled = 'sync_enabled';
const _deleteOrder = [_journal, _currentKey, _legacyKey, _salt];
const _malformed = '{"salt":"fixture-incomplete"';
const _restartable = PendingEncryptionIdentityServerState.restartable;
const _hangGuard = Timeout(Duration(seconds: 15));

void main() {
  setUp(() async {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    await initTestPreferences();
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  for (final comparisonReads in [true, false]) {
    final mode = comparisonReads ? 'comparison' : 'compatibility';
    testWidgets(
      'Retry clears the journal and all key slots in $mode mode',
      (tester) async {
        final fixture = await _pumpDiscard(
          tester,
          comparisonReads: comparisonReads,
        );
        await _tapRetry(tester);
        // Auth subscription cancellation resumes on the regular Dart event loop.
        // Yield to it before building the dialog opened by the Retry result.
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();

        expect(fixture.probes, [_account]);
        expect(fixture.deletes, _deleteOrder);
        expect(fixture.operationsThroughLastDelete, [
          ('read', _journal),
          if (comparisonReads) ...[
            ('read', _currentKey),
            ('read', _legacyKey),
            ('read', _salt),
            ('read', _currentKey),
            ('read', _legacyKey),
            ('read', _salt),
          ],
          ('read', _journal),
          ('delete', _journal),
          ('read', _journal),
          for (final slot in _deleteOrder.skip(1)) ('delete', slot),
        ]);
        expect(
          fixture.operations.skip(fixture.operationsThroughLastDelete.length),
          everyElement(isIn([('read', _journal), ('read', _syncEnabled)])),
        );
        expect(fixture.values, isEmpty);
        expect(fixture.encryption.isInitialized, isFalse);
        expect(
          fixture.container
              .read(hasPendingSyncEncryptionIdentityProvider)
              .value,
          isFalse,
        );
        expect(fixture.container.read(isSyncEncryptionReadyProvider), isFalse);
        expect(fixture.container.read(isSyncReadyProvider), isFalse);
        expect(fixture.successes, hasLength(1));
        expect(fixture.failures, isEmpty);
        final prompt = tester.widget<SyncPassphraseDialog>(
          find.byType(SyncPassphraseDialog),
        );
        expect(prompt.isNewUser, isTrue);
        await drainAnimations(tester);
      },
      timeout: _hangGuard,
    );

    testWidgets(
      'Retry stays unready after a readback error in $mode mode',
      (tester) async {
        final fixture = await _pumpDiscard(
          tester,
          comparisonReads: comparisonReads,
        );
        fixture.onDelete = (key) {
          if (key == _journal) fixture.failReadOnce = _journal;
        };
        await _tapRetry(tester);
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();

        final journalReadsAfterDelete = fixture.operations
            .skip(fixture.operationsThroughLastDelete.length)
            .where((operation) => operation == ('read', _journal))
            .length;
        if (!comparisonReads) {
          // A later ordinary status refresh can observe the journal is gone.
          fixture.container.invalidate(
            hasPendingSyncEncryptionIdentityProvider,
          );
          await tester.pump();
        }
        expect(
          fixture.container
              .read(hasPendingSyncEncryptionIdentityProvider)
              .value,
          isFalse,
        );
        // The former failure refresh reported ready with the old loaded key.
        expect(fixture.container.read(isSyncReadyProvider), isFalse);
        expect(fixture.container.read(isSyncEncryptionReadyProvider), isFalse);
        expect(fixture.deletes, [_journal]);
        if (!comparisonReads) expect(journalReadsAfterDelete, 1);
        expect(fixture.readFailures, [_journal]);
        expect(fixture.values, Map.of(fixture.original)..remove(_journal));
        expect(fixture.failures, hasLength(1));
        expect(fixture.successes, isEmpty);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        final operationCount = fixture.operations.length;
        expect(
          (await fixture.encryption.tryRestoreKey()).hasUsableKey,
          isFalse,
        );
        expect(fixture.operations, hasLength(operationCount));
        expect(fixture.container.read(isSyncReadyProvider), isFalse);
        await drainAnimations(tester);
      },
      timeout: _hangGuard,
    );

    testWidgets(
      'Retry stays unready after a partial slot clear in $mode mode',
      (tester) async {
        final fixture = await _pumpDiscard(
          tester,
          comparisonReads: comparisonReads,
        );
        fixture.failDelete = _legacyKey;
        await _tapRetry(tester);

        expect(fixture.deletes, [_journal, _currentKey, _legacyKey]);
        expect(fixture.values, {
          _legacyKey: fixture.original[_legacyKey],
          _salt: fixture.original[_salt],
        });
        expect(fixture.encryption.isInitialized, isFalse);
        expect(fixture.successes, isEmpty);
        expect(fixture.failures, hasLength(1));
        if (!comparisonReads) {
          fixture.container.invalidate(
            hasPendingSyncEncryptionIdentityProvider,
          );
          await tester.pump();
        }
        expect(
          fixture.container
              .read(hasPendingSyncEncryptionIdentityProvider)
              .value,
          isFalse,
        );
        expect(fixture.container.read(isSyncEncryptionReadyProvider), isFalse);
        expect(fixture.container.read(isSyncReadyProvider), isFalse);
        expect(find.text('Retry'), findsNothing);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        await drainAnimations(tester);
      },
      timeout: _hangGuard,
    );

    test('Commit cleanup after a successful RPC uses $mode reads', () async {
      final fixture = _DiscardFixture(false, comparisonReads: comparisonReads);
      final client = FakeSyncServer.entitled().newClient(userId: _account);
      final auth = fixture.makeAuth(FakeSupabaseAdapter(client));
      fixture.values.clear();
      final salt = Uint8List.fromList(List.filled(32, 5));

      final error = await auth.storeEncryptionIdentity(
        salt: salt,
        verifierCiphertext: 'fixture-verifier',
        verifierNonce: 'fixture-nonce',
      );

      expect(error, isNull);
      expect(fixture.operations, contains(('read', _pendingWipe)));
      expect(fixture.operations.where((operation) => operation.$1 != 'read'), [
        ('write', _journal),
        ('write', _committedSalt),
        ('write', _generation),
        ('delete', _journal),
      ]);
      expect(
        fixture.operations.where((step) => step == ('read', _journal)).length,
        greaterThan(1),
      );
      expect(fixture.values, {
        _committedSalt: base64Encode(salt),
        _generation: '0',
      });
      expect(
        (await client.readProfile())?['verifier_ciphertext'],
        'fixture-verifier',
      );
    });

    test(
      'A different server identity preserves the old pending tuple with $mode reads',
      () async {
        final fixture = _DiscardFixture(
          false,
          comparisonReads: comparisonReads,
        );
        final client = FakeSyncServer.entitled().newClient(userId: _account);
        final auth = fixture.makeAuth(FakeSupabaseAdapter(client));
        final profile = {
          'encryption_salt': base64Encode(List.filled(32, 6)),
          'verifier_ciphertext': 'fixture-existing-verifier',
          'verifier_nonce': 'fixture-existing-nonce',
        };
        await client.writeProfile(profile);
        fixture.values[_journal] = jsonEncode({
          'salt': base64Encode(List.filled(32, 5)),
          'ciphertext': 'fixture-staged-verifier',
          'nonce': 'fixture-staged-nonce',
        });

        expect(
          await auth.retryPendingEncryptionIdentity(),
          contains('confirmation is pending'),
        );
        expect(
          fixture.operations.where((operation) => operation.$1 != 'read'),
          isEmpty,
        );
        expect(fixture.operations, contains(('read', _pendingWipe)));
        expect(fixture.values[_journal], contains('fixture-staged-verifier'));
        expect(
          await client.readProfile(),
          containsPair('verifier_ciphertext', profile['verifier_ciphertext']),
        );
      },
    );
  }

  testWidgets('Retry refuses confirmation before reading the journal', (
    tester,
  ) async {
    final fixture = await _pumpDiscard(tester, confirmationRequired: true);
    await _tapRetry(tester);

    expect(fixture.journalReads, isEmpty);
    expect(fixture.probes, isEmpty);
    await _expectPreserved(fixture);
    // Baseline also refuses before reading. The rejected candidate bypassed it.
    await drainAnimations(tester);
  }, timeout: _hangGuard);

  testWidgets(
    'Retry rechecks confirmation when the namespace queue admits it',
    (tester) async {
      final fixture = await _pumpDiscard(tester);
      final release = Completer<void>();
      final reply = Completer<PendingEncryptionIdentityServerState>();
      final predecessor = serializeSyncKeyMaterialMutation(
        fixture.secondHandle,
        () => release.future,
      );
      fixture.serverReply = () => reply.future;
      try {
        await _tapRetry(tester);
        expect(fixture.probes, [_account]);
        reply.complete(_restartable);
        await tester.pump();
        fixture.requireConfirmation();
      } finally {
        if (!reply.isCompleted) reply.complete(_restartable);
        release.complete();
        await predecessor;
      }
      await tester.pump();

      await _expectPreserved(fixture);
      expect(fixture.failures, hasLength(1));
      await drainAnimations(tester);
    },
    timeout: _hangGuard,
  );

  testWidgets(
    'Retry preserves a valid replacement from the same namespace',
    (tester) async {
      final fixture = await _pumpDiscard(tester);
      final valid = jsonEncode({
        'salt': fixture.original[_salt],
        'ciphertext': 'fixture-replacement-verifier',
        'nonce': 'fixture-replacement-nonce',
      });
      final release = Completer<void>();
      final predecessor = serializeSyncKeyMaterialMutation(
        fixture.secondHandle,
        () async {
          await release.future;
          await fixture.secondHandle.write(_journal, valid);
        },
      );
      fixture.serverReply = () async {
        fixture.beforeReturningJournal = () async {
          // A non-queued final read can capture the old bytes as the predecessor
          // replaces them. Waiting for the predecessor in the read fixture makes
          // this ordering deterministic on the original implementation.
          if (!release.isCompleted) release.complete();
          await predecessor;
        };
        return _restartable;
      };
      try {
        await _tapRetry(tester);
      } finally {
        if (!release.isCompleted) release.complete();
        await predecessor;
      }
      await tester.pump();

      await _expectPreserved(fixture, replacement: {_journal: valid});
      expect(fixture.failures, isEmpty);
      await drainAnimations(tester);
    },
    timeout: _hangGuard,
  );

  testWidgets(
    'Retry preserves newer keys with the same malformed journal',
    (tester) async {
      final fixture = await _pumpDiscard(tester);
      const newerKey = 'fixture-newer-key-slot';
      final release = Completer<void>();
      final predecessor = serializeSyncKeyMaterialMutation(
        fixture.secondHandle,
        () async {
          await release.future;
          await fixture.secondHandle.write(_currentKey, newerKey);
        },
      );
      fixture.serverReply = () async {
        fixture.beforeReturningJournal = () async {
          if (!release.isCompleted) release.complete();
          await predecessor;
        };
        return _restartable;
      };
      try {
        await _tapRetry(tester);
      } finally {
        if (!release.isCompleted) release.complete();
        await predecessor;
      }
      await tester.pump();

      await _expectPreserved(fixture, replacement: {_currentKey: newerKey});
      await drainAnimations(tester);
    },
    timeout: _hangGuard,
  );

  testWidgets(
    'Retry stops further deletes when confirmation is withdrawn',
    (tester) async {
      final fixture = await _pumpDiscard(tester);
      fixture.onDelete = (key) {
        if (key == _currentKey) fixture.requireConfirmation();
      };
      await _tapRetry(tester);

      expect(fixture.deletes, [_journal, _currentKey]);
      expect(fixture.values, {
        _legacyKey: fixture.original[_legacyKey],
        _salt: fixture.original[_salt],
      });
      expect(fixture.encryption.isInitialized, isFalse);
      expect(fixture.successes, isEmpty);
      expect(fixture.failures, hasLength(1));
      expect(find.byType(SyncPassphraseDialog), findsNothing);
      await drainAnimations(tester);
    },
    timeout: _hangGuard,
  );

  for (final (departure, reason) in [
    ('confirmation', 'sync_confirmation_required'),
    ('sign-out', 'sync_authenticated_session_missing'),
  ]) {
    testWidgets(
      'A restarted recovery stops being current after $departure',
      (tester) async {
        final fixture = await _pumpDiscard(tester);
        final recovery = (await tester.runAsync(
          fixture.container
              .read(settingsSyncControllerProvider)
              .discardMalformedPendingEncryptionIdentity,
        ))!;

        expect(
          recovery.result,
          MalformedPendingIdentityRecoveryResult.restarted,
        );
        expect(recovery.isCurrent(), isTrue);
        expect(fixture.failures, isEmpty);
        if (departure == 'confirmation') {
          fixture.requireConfirmation();
        } else {
          await tester.runAsync(fixture.supabase.auth.signOut);
        }
        // The owner read now throws. The check reports it and answers false.
        expect(recovery.isCurrent(), isFalse);
        expect(fixture.failures.single, contains(' reason=$reason '));
        expect(fixture.successes, hasLength(1));
        await tester.pump();
        await drainAnimations(tester);
      },
      timeout: _hangGuard,
    );
  }

  testWidgets('A recovery that did not restart is never current', (
    tester,
  ) async {
    final fixture = await _pumpDiscard(tester);
    fixture.serverReply = () async =>
        PendingEncryptionIdentityServerState.different;
    final recovery = (await tester.runAsync(
      fixture.container
          .read(settingsSyncControllerProvider)
          .discardMalformedPendingEncryptionIdentity,
    ))!;

    expect(
      recovery.result,
      MalformedPendingIdentityRecoveryResult.serverIdentityDifferent,
    );
    expect(recovery.isCurrent(), isFalse);
    expect(fixture.failures, isEmpty);
    await _expectPreserved(fixture);
    await drainAnimations(tester);
  }, timeout: _hangGuard);

  for (final state in [
    PendingEncryptionIdentityServerState.different,
    PendingEncryptionIdentityServerState.unavailable,
  ]) {
    testWidgets(
      'Retry preserves local records when the server is ${state.name}',
      (tester) async {
        final fixture = await _pumpDiscard(tester);
        fixture.serverReply = () async => state;
        await _tapRetry(tester);

        expect(fixture.probes, [_account]);
        await _expectPreserved(fixture);
        await drainAnimations(tester);
      },
      timeout: _hangGuard,
    );
  }
}

Future<void> _tapRetry(WidgetTester tester) async {
  final retry = find.text('Retry');
  expect(retry, findsOneWidget);
  await tester.ensureVisible(retry);
  await tester.tap(retry);
  await tester.pump();
  await tester.pump();
}

Future<void> _expectPreserved(
  _DiscardFixture fixture, {
  Map<String, String> replacement = const {},
}) async {
  expect(fixture.deletes, isEmpty);
  expect(fixture.values, {...fixture.original, ...replacement});
  expect(await fixture.encryption.downloadRecoveryKeyRef(), fixture.loadedKey);
  expect(fixture.successes, isEmpty);
  expect(find.byType(SyncPassphraseDialog), findsNothing);
}

Future<_DiscardFixture> _pumpDiscard(
  WidgetTester tester, {
  bool confirmationRequired = false,
  bool comparisonReads = true,
}) async {
  final fixture = _DiscardFixture(
    confirmationRequired,
    comparisonReads: comparisonReads,
  );
  final supabase = FakeSupabaseAdapter(
    FakeSyncServer.entitled().newClient(userId: _account),
    userEmail: 'owner@example.test',
  );
  fixture.supabase = supabase;
  final auth = fixture.makeAuth(supabase);

  final showSettings = ValueNotifier(false);
  const fixtureKey = ValueKey('discard-settings-fixture');
  addTearDown(showSettings.dispose);
  await pumpScreen(
    tester,
    child: ValueListenableBuilder<bool>(
      key: fixtureKey,
      valueListenable: showSettings,
      builder: (_, visible, _) =>
          visible ? const SyncSettingsScreen() : const SizedBox.shrink(),
    ),
    overrides: [
      localDataIdentityProvider.overrideWithBuild((_, _) => fixture.identity),
      secureStorageProvider.overrideWithValue(fixture.storage),
      syncAuthProvider.overrideWithValue(auth),
      syncServiceProvider.overrideWithValue(MockSyncService()),
      syncEncryptionProvider.overrideWith(SyncEncryptionService.new),
      syncIdentityGuardProvider.overrideWith(
        (ref) => SyncIdentityGuard(
          identity: ref.watch(localDataIdentityProvider),
          currentSupabaseUserId: () => supabase.auth.currentUser?.id,
          partitionStatus: () =>
              ref.read(localDataPartitionControllerProvider).status,
          syncConfirmationRequired: fixture.confirmationRequired,
        ),
      ),
      hasSyncSaltProvider.overrideWith((_) async => false),
      syncUnlockStateProvider.overrideWithValue(
        const SyncUnlockState.unverified(),
      ),
      pendingEncryptionIdentityServerStateReaderProvider.overrideWithValue((
        account,
      ) {
        fixture.probes.add(account);
        return fixture.serverReply();
      }),
    ],
  );
  fixture.container = ProviderScope.containerOf(
    tester.element(find.byKey(fixtureKey)),
    listen: false,
  );
  fixture.encryption = fixture.container.read(syncEncryptionProvider.notifier);
  expect((await fixture.encryption.tryRestoreKey()).hasUsableKey, isTrue);
  fixture.loadedKey = await fixture.encryption.downloadRecoveryKeyRef();
  showSettings.value = true;
  await tester.pump();
  // Wait for the real reader to finish, including Riverpod's retry backoff
  // for a confirmation refusal. The screen only offers Retry on AsyncError.
  final pending = hasPendingSyncEncryptionIdentityProvider;
  for (var i = 0; i < 12 && !fixture.container.read(pending).hasError; i++) {
    await tester.pump(const Duration(seconds: 7));
  }
  expect(fixture.container.read(pending).hasError, isTrue);
  await tester.pump();
  await tester.scrollUntilVisible(
    find.text('Retry'),
    150,
    scrollable: find.byType(Scrollable).first,
  );
  fixture.journalReads.clear();
  fixture.operations.clear();
  return fixture;
}

class _DiscardFixture {
  _DiscardFixture(this.confirmationRequired, {required bool comparisonReads})
    : storage = SecureStorageService(
        localDataIdentity: _identity,
        syncIdentityComparisonReadsForTesting: comparisonReads,
      ) {
    final profile = storage.argon2idParameters;
    original = {
      _journal: _malformed,
      _currentKey: jsonEncode({
        'version': 3,
        'kdf': 'ARGON2ID',
        'kdf_version': 1,
        'memory_kib': profile.memoryKiB,
        'iterations': profile.iterations,
        'parallelism': profile.parallelism,
        'key_length': profile.keyLengthBytes,
        'current_key': base64Encode(List.filled(32, 1)),
        'salt': base64Encode(List.filled(32, 2)),
      }),
      _legacyKey: base64Encode(List.filled(32, 3)),
      _salt: base64Encode(List.filled(32, 4)),
    };
    values = Map.of(original);
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, _onStorageCall);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }

  static final _identity = LocalDataIdentity.authenticated(_account);
  final identity = _identity;
  final SecureStorageService storage;
  late final secondHandle = SecureStorageService(localDataIdentity: identity);
  final deletes = <String>[];
  final journalReads = <String?>[];
  final operations = <(String, String)>[];
  List<(String, String)> get operationsThroughLastDelete => operations
      .take(operations.lastIndexWhere((entry) => entry.$1 == 'delete') + 1)
      .toList();
  final readFailures = <String>[];
  final probes = <String>[];
  final logs = captureServiceFailureLogs();
  late final Map<String, String> original;
  late final Map<String, String> values;
  late final ProviderContainer container;
  late final FakeSupabaseAdapter supabase;
  late final SyncEncryptionService encryption;
  late final String loadedKey;
  bool confirmationRequired;
  String? failDelete;
  String? failReadOnce;
  void Function(String)? onDelete;
  Future<void> Function()? beforeReturningJournal;
  Future<PendingEncryptionIdentityServerState> Function() serverReply =
      () async => _restartable;

  Iterable<String> get successes => logs.where(
    (line) => line.contains(
      'event=${LogEvents.settingsPendingIdentityRecoveryOk.id} ',
    ),
  );
  Iterable<String> get failures => logs.where(
    (line) => line.contains(
      'event=${LogEvents.settingsPendingIdentityRecoveryFailed.id} ',
    ),
  );

  void requireConfirmation() {
    confirmationRequired = true;
    container.invalidate(syncIdentityGuardProvider);
  }

  SyncAuthService makeAuth(FakeSupabaseAdapter supabase) {
    final auth = SyncAuthService(
      supabaseClient: supabase,
      secureStorage: storage,
      ownershipGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => supabase.auth.currentUser?.id,
        syncConfirmationRequired: confirmationRequired,
      ),
    );
    addTearDown(supabase.auth.dispose);
    addTearDown(auth.dispose);
    return auth;
  }

  Future<Object?> _onStorageCall(MethodCall call) async {
    final physical = (call.arguments as Map)['key'] as String;
    if (physical == 'unboundchat.pending_anonymous_account_setup_v1') {
      expect(call.method, 'read');
      return null;
    }
    final key = physical.split('.').last;
    expect(physical, storage.physicalKeyForTesting(key));
    if (call.method == 'containsKey') {
      // The compatibility presence probe is a logical read of this slot.
      operations.add(('read', key));
      return values.containsKey(key);
    }
    operations.add((call.method, key));
    switch (call.method) {
      case 'read':
        if (key == failReadOnce) {
          failReadOnce = null;
          readFailures.add(key);
          throw PlatformException(code: 'fixture_read_failure');
        }
        final snapshot = values[key];
        if (key == _journal) {
          journalReads.add(snapshot);
          await beforeReturningJournal?.call();
        }
        return snapshot;
      case 'write':
        values[key] = (call.arguments as Map)['value'] as String;
        return null;
      case 'delete':
        deletes.add(key);
        if (key == failDelete) {
          throw PlatformException(code: 'fixture_delete_failure');
        }
        values.remove(key);
        onDelete?.call(key);
        return null;
      default:
        fail('Unexpected secure-storage operation ${call.method}');
    }
  }
}
