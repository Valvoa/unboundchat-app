// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show AuthClientOptions, PostgrestException, SupabaseClient, User;
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/settings_account_authority.dart';
import '../../../helpers/staged_sync_encryption.dart';

const _user = User(
  id: 'user-one',
  appMetadata: {},
  userMetadata: {},
  aud: 'authenticated',
  createdAt: '2026-11-20T00:00:00Z',
);

/// A signed-in account whose server entitlement answer is [read].
({
  ProviderContainer container,
  MockSyncAuthService auth,
  MockSyncService sync,
  List<String> logs,
  List<String> asked,
})
_fixture(Future<bool?> Function(String userId) read) {
  final auth = MockSyncAuthService();
  final sync = MockSyncService();
  final logs = <String>[];
  final asked = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  when(() => auth.userId).thenAnswer((_) => auth.currentUser?.id);
  when(() => auth.currentUser).thenReturn(_user);
  when(() => auth.prepareForAuthDeparture()).thenAnswer((_) async {});
  when(() => sync.beginLocalAccountReset()).thenAnswer((_) async {});
  when(() => sync.cancelLocalAccountReset()).thenReturn(null);
  when(
    () => auth.wipeAllRemoteData(
      forIdentityReset: any(named: 'forIdentityReset'),
      expectedUserId: any(named: 'expectedUserId'),
    ),
  ).thenAnswer((_) async => WipeRemoteResult(success: true));
  final container = ProviderContainer(
    overrides: [
      // The entitlement check sits under the paused-wipe refusal.
      syncIdentityResetOfferedProvider.overrideWithValue(true),
      syncAuthProvider.overrideWithValue(auth),
      syncServiceProvider.overrideWithValue(sync),
      syncEncryptionProvider.overrideWith(StagedSyncEncryption.new),
      identityResetSyncEntitlementReaderProvider.overrideWithValue((userId) {
        asked.add(userId);
        return read(userId);
      }),
    ],
  );
  addTearDown(container.dispose);
  return (
    container: container,
    auth: auth,
    sync: sync,
    logs: logs,
    asked: asked,
  );
}

void _expectNothingWiped(
  ({
    ProviderContainer container,
    MockSyncAuthService auth,
    MockSyncService sync,
    List<String> logs,
    List<String> asked,
  })
  f,
) {
  verifyNever(
    () => f.auth.wipeAllRemoteData(
      forIdentityReset: any(named: 'forIdentityReset'),
      expectedUserId: any(named: 'expectedUserId'),
    ),
  );
  // The local account reset never begins, so local sync state is untouched.
  verifyNever(() => f.sync.beginLocalAccountReset());
  verifyNever(() => f.sync.cancelLocalAccountReset());
  verifyNever(() => f.auth.prepareForAuthDeparture());
}

void main() {
  test('a free account asks the server once and wipes nothing', () async {
    final f = _fixture((_) async => false);

    final result = await f.container
        .read(settingsSyncControllerProvider)
        .wipeAllRemoteData(forIdentityReset: true);

    expect(f.asked, ['user-one']);
    expect(result.success, isFalse);
    expect(result.refusedBeforeWipe, SettingsWipeRefusal.notEntitled);
    expect(result.outcomeUnknown, isFalse);
    expect(result.errorCode, AppErrorCode.syncCloudPermissionDenied);
    _expectNothingWiped(f);
    final refusal = f.logs.where(
      (line) => line.contains('event=sync.remote_wipe.blocked'),
    );
    expect(refusal, hasLength(1));
    expect(refusal.single, contains('reason=not_entitled'));
  });

  for (final failure in <String, Future<bool?> Function(String)>{
    'a failed request': (_) async => throw Exception('network down'),
    'a malformed answer': (_) async => null,
    'a reader that throws before returning': (_) =>
        throw StateError('client missing'),
  }.entries) {
    test('${failure.key} refuses as retryable and wipes nothing', () async {
      final f = _fixture(failure.value);

      final result = await f.container
          .read(settingsSyncControllerProvider)
          .wipeAllRemoteData(forIdentityReset: true);

      expect(result.success, isFalse);
      expect(
        result.refusedBeforeWipe,
        SettingsWipeRefusal.entitlementCheckFailed,
      );
      expect(result.outcomeUnknown, isFalse);
      _expectNothingWiped(f);
      final refusal = f.logs.where(
        (line) => line.contains('event=sync.remote_wipe.blocked'),
      );
      expect(refusal, hasLength(1));
      expect(refusal.single, contains('reason=entitlement_check_failed'));
      expect(f.logs.join('\n'), isNot(contains('network down')));
    });
  }

  test('a timed-out check is an unknown outcome and wipes nothing', () async {
    final f = _fixture((_) async => throw TimeoutException('deadline'));

    final result = await f.container
        .read(settingsSyncControllerProvider)
        .wipeAllRemoteData(forIdentityReset: true);

    expect(
      result.refusedBeforeWipe,
      SettingsWipeRefusal.entitlementCheckFailed,
    );
    expect(result.errorCode, AppErrorCode.syncCloudReadOutcomeUnknown);
    _expectNothingWiped(f);
  });

  test('an account change during the check wipes nothing', () async {
    late final MockSyncAuthService auth;
    final f = _fixture((_) async {
      when(() => auth.currentUser).thenReturn(null);
      return true;
    });
    auth = f.auth;

    final result = await f.container
        .read(settingsSyncControllerProvider)
        .wipeAllRemoteData(forIdentityReset: true);

    expect(
      result.refusedBeforeWipe,
      SettingsWipeRefusal.entitlementCheckFailed,
    );
    expect(result.errorCode, AppErrorCode.syncIdentityMismatch);
    _expectNothingWiped(f);
  });

  test('an entitled account wipes exactly as before', () async {
    final f = _fixture((_) async => true);

    final result = await f.container
        .read(settingsSyncControllerProvider)
        .wipeAllRemoteData(forIdentityReset: true);

    expect(f.asked, ['user-one']);
    expect(result.success, isTrue);
    expect(result.refusedBeforeWipe, isNull);
    verify(() => f.sync.beginLocalAccountReset()).called(1);
    verify(
      () => f.auth.wipeAllRemoteData(
        forIdentityReset: true,
        expectedUserId: 'user-one',
      ),
    ).called(1);
    verifyNever(() => f.auth.prepareForAuthDeparture());
    verifyNever(() => f.sync.cancelLocalAccountReset());
    expect(
      f.logs.where((line) => line.contains('event=sync.remote_wipe.blocked')),
      isEmpty,
    );
  });

  for (final withAuthority in [true, false]) {
    test(
      withAuthority
          ? 'reset identity refreshes the encryption write gate before storage'
          : 'identity storage without reset authority skips the gate refresh',
      () async {
        final f = _fixture((_) async => true);
        final authority = withAuthority ? TestAccountAuthority() : null;
        final operation = f.auth.stubEncryptionIdentityOperation(
          owner: _user.id,
        );
        when(operation.requireCurrent).thenReturn(null);
        final salt = Uint8List(16);
        when(f.auth.isArgon2idSyncWriteEnabled).thenAnswer((_) async => true);
        Future<String?> store() => f.auth.storeEncryptionIdentity(
          salt: salt,
          verifierCiphertext: 'new-random-verifier',
          verifierNonce: 'new-random-nonce',
          operation: operation,
        );
        when(store).thenAnswer((_) async => null);

        final result = await f.container
            .read(settingsSyncControllerProvider)
            .storeCurrentEncryptionIdentity(salt, resetAuthority: authority);

        expect(result, isNull);
        if (withAuthority) {
          verifyInOrder([f.auth.isArgon2idSyncWriteEnabled, store]);
          verifyNever(f.auth.isArgon2idSyncWriteEnabled);
          verifyNever(store);
        } else {
          verify(store).called(1);
          verifyNever(f.auth.isArgon2idSyncWriteEnabled);
        }
      },
    );
  }

  group('the default reader asks can_user_sync for the account', () {
    Future<bool?> ask(Object? body, [int status = 200]) async {
      final requests = <http.Request>[];
      final client = SupabaseClient(
        'https://example.supabase.co',
        'anon-key',
        authOptions: const AuthClientOptions(autoRefreshToken: false),
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(
            jsonEncode(body),
            status,
            headers: const {'content-type': 'application/json'},
            request: request,
          );
        }),
      );
      addTearDown(client.dispose);
      final container = ProviderContainer(
        overrides: [supabaseClientProvider.overrideWithValue(client)],
      );
      addTearDown(container.dispose);
      try {
        return await container.read(identityResetSyncEntitlementReaderProvider)(
          'user-one',
        );
      } finally {
        expect(requests, hasLength(1));
        expect(requests.single.method, 'POST');
        expect(requests.single.url.path, '/rest/v1/rpc/can_user_sync');
        expect(jsonDecode(requests.single.body), {'check_user_id': 'user-one'});
      }
    }

    test('true and false pass through', () async {
      expect(await ask(true), isTrue);
      expect(await ask(false), isFalse);
    });

    test('a non-boolean answer is null', () async {
      expect(await ask(null), isNull);
      expect(await ask({'allowed': true}), isNull);
    });

    test('a server error throws', () async {
      await expectLater(
        ask({'code': 'PGRST202', 'message': 'missing'}, 404),
        throwsA(isA<PostgrestException>()),
      );
    });
  });

  test('the plain privacy wipe still runs for a free account', () async {
    final f = _fixture((_) async => false);

    final result = await f.container
        .read(settingsSyncControllerProvider)
        .wipeAllRemoteData();

    expect(f.asked, isEmpty, reason: 'only an identity reset asks');
    expect(result.success, isTrue);
    verifyInOrder([
      () => f.auth.prepareForAuthDeparture(),
      () => f.sync.beginLocalAccountReset(),
      () => f.auth.wipeAllRemoteData(
        forIdentityReset: false,
        expectedUserId: 'user-one',
      ),
    ]);
  });
}
