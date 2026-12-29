// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/auth/sync_reset_dispatch_journal.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

const _owner = 'fixture-owner';
const _other = 'fixture-other';
const _journalKey = 'sync_reset_dispatch_journal';
const _legacyKey = 'sync_pending_remote_wipe';
const _capability = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';
const _record = {
  'expected_generation': 7,
  'capability': _capability,
  'phase': 'dispatching',
};

SecureStorageService _storage(String owner) => SecureStorageService(
  localDataIdentity: LocalDataIdentity.authenticated(owner),
);

class _JournalFaultPlatform extends TestFlutterSecureStoragePlatform {
  _JournalFaultPlatform() : super({});

  final journalCalls = <String>[];
  String? watchedKey;
  String? unreadableKey;
  int bulkReadFaults = 0;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key == watchedKey || key == unreadableKey) journalCalls.add('read');
    return super.read(key: key, options: options);
  }

  @override
  Future<Map<String, String>> readAll({
    required Map<String, String> options,
  }) async {
    if (data.containsKey(watchedKey)) journalCalls.add('readAll');
    if (data.containsKey(unreadableKey)) {
      bulkReadFaults++;
      throw StateError('Journal storage unavailable during readAll');
    }
    return super.readAll(options: options);
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    if (key == watchedKey || key == unreadableKey) journalCalls.add('write');
    await super.write(key: key, value: value, options: options);
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key == watchedKey || key == unreadableKey) journalCalls.add('delete');
    await super.delete(key: key, options: options);
  }
}

class _SessionFixture {
  _SessionFixture() {
    client = SupabaseClient(
      'http://127.0.0.1:1',
      'fixture',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient(_respond),
    );
    addTearDown(client.dispose);
  }

  late final SupabaseClient client;
  final events = <String>[];
  final dispatches = <Map<String, dynamic>>[];

  Future<http.Response> _respond(http.Request request) async {
    final path = request.url.path;
    if (path.endsWith('/token')) {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final owner = body['email'] == 'owner@example.test' ? _owner : _other;
      return _json({
        'access_token': 'e30.e30.fixture',
        'token_type': 'bearer',
        'user': {
          'id': owner,
          'app_metadata': {},
          'user_metadata': {},
          'aud': '',
        },
      }, request);
    }
    if (path.endsWith('/logout')) {
      events.add('logout:${request.url.queryParameters['scope']}');
      return http.Response('', 204, request: request);
    }
    if (path.endsWith('/rpc/wipe_own_sync_data_v2')) {
      dispatches.add(jsonDecode(request.body) as Map<String, dynamic>);
      return _json({'reset_generation': 8}, request);
    }
    if (path.endsWith('/sync-blob-storage')) {
      return _json({'deleted': 0, 'pending': 0}, request);
    }
    throw StateError('Unexpected fixture request');
  }

  http.Response _json(Object body, http.Request request) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
    request: request,
  );

  Future<SyncAuthService> signIn(SecureStorageService storage) async {
    final owner = storage.localDataIdentity.userId;
    await client.auth.signInWithPassword(
      email: owner == _owner ? 'owner@example.test' : 'other@example.test',
      password: 'fixture',
    );
    expect(client.auth.currentUser?.id, owner);
    final service = SyncAuthService(
      supabaseClient: client,
      secureStorage: storage,
      blobStore: PresignedS3BlobStore(supabase: client),
      useDesktopGoogleSignIn: true,
      useLoopbackAuth: false,
      switchLocalDataIdentity: (userId) async {
        expect(userId, isNull);
        expect(client.auth.currentSession, isNull);
        events.add('guest');
        return true;
      },
    );
    addTearDown(service.dispose);
    return service;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _JournalFaultPlatform platform;
  setUp(() {
    final previous = FlutterSecureStoragePlatform.instance;
    platform = _JournalFaultPlatform();
    FlutterSecureStoragePlatform.instance = platform;
    addTearDown(() => FlutterSecureStoragePlatform.instance = previous);
    PackageInfo.setMockInitialValues(
      appName: '',
      packageName: '',
      version: '',
      buildNumber: '638',
      buildSignature: '',
    );
  });

  for (final allDevices in [false, true]) {
    final scope = allDevices ? 'all devices' : 'local';
    test(
      'sign-out under a secure-storage read fault ends as before cut 3 ($scope)',
      () async {
        final storage = _storage(_owner);
        final session = _SessionFixture();
        final service = await session.signIn(storage);
        const keyRecord = 'fixture-device-key';
        await storage.write('e2e_device_keys_v1', keyRecord);
        await storage.write(_journalKey, jsonEncode(_record));
        platform.unreadableKey = storage.physicalKeyForTesting(_journalKey);

        final loggedEvents = <String>[];
        AppLogger.instance.installBreadcrumbSink((
          event, {
          category,
          type,
          data,
        }) {
          loggedEvents.add(event);
        });
        addTearDown(AppLogger.instance.clearBreadcrumbSink);

        await expectLater(
          allDevices ? service.signOutAllDevices() : service.signOut(),
          throwsA(
            isA<DeviceKeyStoreException>().having(
              (error) => error.message,
              'message',
              'Device key operation unavailable',
            ),
          ),
        );

        expect(session.client.auth.currentSession, isNull);
        expect(service.currentState, SyncAuthState.unauthenticated);
        expect(session.events, [
          if (allDevices) 'logout:global',
          'logout:local',
          'guest',
        ]);
        expect(platform.bulkReadFaults, 1);
        expect(
          platform.data[storage.physicalKeyForTesting('e2e_device_keys_v1')],
          keyRecord,
        );
        expect(loggedEvents, contains(LogEvents.syncDepartedErasureFailed.id));
        expect(
          loggedEvents,
          isNot(contains(LogEvents.syncRemoteWipeStarted.id)),
        );
        expect(platform.journalCalls, isEmpty);
        expect(session.dispatches, isEmpty);
      },
    );
  }

  test(
    'a different signed-in account cannot read or replay the saved journal',
    () async {
      final owner = _storage(_owner);
      await owner.write(_journalKey, jsonEncode(_record));
      final session = _SessionFixture();
      final original = await session.signIn(owner);
      await original.signOut();
      await original.dispose();

      platform.watchedKey = owner.physicalKeyForTesting(_journalKey);
      final other = _storage(_other);
      final next = await session.signIn(other);
      expect(await SyncResetDispatchJournal(other).read(), isNull);
      expect(platform.journalCalls, isEmpty);
      expect(session.dispatches, isEmpty);
      expect(next.currentState, isNot(SyncAuthState.unauthenticated));
    },
  );

  test(
    'same account replays its saved reset once after signing in again',
    () async {
      final owner = _storage(_owner);
      final session = _SessionFixture();
      final original = await session.signIn(owner);
      await owner.write(_journalKey, jsonEncode(_record));
      await original.signOut();
      await original.dispose();

      final next = await session.signIn(_storage(_owner));
      expect(
        (await next.dispatchFreshReset()).status,
        SyncResetDispatchStatus.settled,
      );
      expect(
        (await next.dispatchFreshReset()).status,
        SyncResetDispatchStatus.settled,
      );
      final dispatch = session.dispatches.single;
      expect(dispatch['p_expected_generation'], 7);
      expect(dispatch['p_capability'] == _capability, isTrue);
    },
  );

  test('whole-account secure erasure removes both wipe slots', () async {
    final owner = _storage(_owner);
    final other = _storage(_other);
    for (final storage in [owner, other]) {
      await storage.write(_journalKey, jsonEncode(_record));
      await storage.write(_legacyKey, 'fixture-receipt');
    }

    await owner.deleteAccountNamespace();

    expect(await owner.read(_journalKey), isNull);
    expect(await owner.read(_legacyKey), isNull);
    expect(await other.read(_journalKey), isNotNull);
    expect(await other.read(_legacyKey), isNotNull);
  });
}
