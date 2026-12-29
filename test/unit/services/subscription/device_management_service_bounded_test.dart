// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/services/installation/installation_identity_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/device_management_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';

import '../../../helpers/mock_services.dart';

class _InstallStore implements InstallationIdentityStore {
  String? marker;
  @override
  Future<String?> read(String key) async => marker;
  @override
  Future<bool> write(String key, String value) async {
    marker = value;
    return true;
  }
}

InstallationIdentityService _identity(String uuid) =>
    InstallationIdentityService(
      store: _InstallStore(),
      uuidGenerator: () => uuid,
    );

class _MockGoTrueClient extends Mock implements GoTrueClient {}

User _user(String id) {
  return User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: DateTime.utc(2026, 7, 27).toIso8601String(),
  );
}

void main() {
  late MockSupabaseClient supabase;
  late _MockGoTrueClient auth;
  late SupabaseClient queryClient;
  late Completer<http.Response> remoteResponse;
  late List<String> logLines;
  late List<String> requests;
  late List<String> registeredIds;
  late List<Uri> requestUrls;
  String? missingRpcCode;
  PostgrestException? registrationFailure;
  int tableStatus = 200;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    requests = [];
    requestUrls = [];
    missingRpcCode = null;
    registrationFailure = null;
    tableStatus = 200;
    registeredIds = [];
    remoteResponse = Completer<http.Response>();
    queryClient = SupabaseClient(
      'https://example.supabase.co',
      'anon-key',
      httpClient: MockClient((request) async {
        requests.add(request.url.path);
        requestUrls.add(request.url);
        if (missingRpcCode != null && request.url.path.contains('/rpc/')) {
          return http.Response(
            jsonEncode({
              'code': missingRpcCode,
              'message': 'Could not find the function',
            }),
            404,
            headers: const {'content-type': 'application/json'},
            request: request,
          );
        }
        if (missingRpcCode != null &&
            request.url.path.endsWith('/user_devices')) {
          return http.Response(
            tableStatus == 200
                ? jsonEncode([
                    {
                      'id': 'one',
                      'device_id': '11111111-1111-4111-8111-111111111111',
                      'platform': 'android',
                    },
                    {
                      'id': 'two',
                      'device_id': 'desktop',
                      'platform': 'windows',
                    },
                  ])
                : jsonEncode({'code': '503', 'message': 'offline'}),
            tableStatus,
            headers: const {'content-type': 'application/json'},
            request: request,
          );
        }
        if (request.url.path.endsWith('/register_own_device_session')) {
          if (registrationFailure case final error?) {
            return http.Response(
              jsonEncode({'code': error.code, 'message': error.message}),
              400,
              headers: const {'content-type': 'application/json'},
              request: request,
            );
          }
          registeredIds.add(
            (jsonDecode(request.body) as Map)['p_device_id'] as String,
          );
          return http.Response(
            'null',
            200,
            headers: const {'content-type': 'application/json'},
            request: request,
          );
        }
        final response = await remoteResponse.future;
        return http.Response.bytes(
          response.bodyBytes,
          response.statusCode,
          headers: response.headers,
          request: request,
        );
      }),
    );
    supabase = MockSupabaseClient();
    auth = _MockGoTrueClient();
    logLines = [];

    when(() => supabase.auth).thenReturn(auth);
    when(() => auth.currentUser).thenReturn(_user('user-1'));
    when(() => supabase.from(any())).thenAnswer((invocation) {
      final table = invocation.positionalArguments.single as String;
      return queryClient.from(table);
    });
    when(() => supabase.rpc(any(), params: any(named: 'params'))).thenAnswer(
      (invocation) => queryClient.rpc(
        invocation.positionalArguments.single as String,
        params: invocation.namedArguments[#params] as Map<String, dynamic>?,
      ),
    );
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    if (!remoteResponse.isCompleted) {
      remoteResponse.complete(
        http.Response(
          '[]',
          200,
          headers: const {'content-type': 'application/json'},
        ),
      );
    }
    await queryClient.dispose();
  });

  DeviceManagementService buildService() {
    return DeviceManagementService(
      supabase,
      installationIdentity: _identity('11111111-1111-4111-8111-111111111111'),
      timeouts: const SyncTimeouts(
        read: Duration(milliseconds: 5),
        write: Duration(milliseconds: 5),
      ),
    );
  }

  for (final code in ['PGRST202', '404']) {
    test(
      'missing list $code reads explicit legacy columns with no sign-out',
      () async {
        missingRpcCode = code;
        final service = buildService();
        final devices = await service.getDevices();
        expect(devices, hasLength(2));
        expect(devices.every((device) => !device.canSignOut), isTrue);
        expect(devices.first.isCurrentDevice, isTrue);
        expect(devices.last.isCurrentDevice, isFalse);
        final query = requestUrls.last.queryParameters;
        expect(
          query['select'],
          'id,device_id,device_name,platform,last_active_at,first_registered_at',
        );
        expect(query['user_id'], 'eq.user-1');
        expect(query['is_active'], 'eq.true');
        await service.registerDevice();
        await service.getDevices();
        expect(requests.where((path) => path.contains('/rpc/')), hasLength(1));
        expect(
          logLines.where(
            (line) => line.contains(
              'subscription.device_session_availability.observed',
            ),
          ),
          hasLength(1),
        );
      },
    );
  }

  test('legacy fallback still surfaces a real read error', () async {
    missingRpcCode = 'PGRST202';
    tableStatus = 403;
    await expectLater(
      buildService().getDevices(),
      throwsA(isA<PostgrestException>()),
    );
  });

  test(
    'device screen binds the caller before exposing signed-in devices',
    () async {
      SharedPreferences.setMockInitialValues({
        'analytics_device_id': '11111111-1111-4111-8111-111111111111',
      });
      remoteResponse.complete(
        http.Response(
          '[{"id":"row","device_id":"phone","platform":"android","is_current_device":true}]',
          200,
          headers: const {'content-type': 'application/json'},
        ),
      );
      final authenticated = ProviderContainer(
        overrides: [
          supabaseReadyProvider.overrideWithValue(false),
          deviceManagementServiceProvider.overrideWithValue(
            DeviceManagementService(
              supabase,
              installationIdentity: _identity(
                '11111111-1111-4111-8111-111111111111',
              ),
            ),
          ),
        ],
      );
      addTearDown(authenticated.dispose);
      expect(
        (await authenticated.read(
          userDevicesProvider.future,
        )).single.isCurrentDevice,
        isTrue,
      );
      expect(requests, [
        '/rest/v1/rpc/register_own_device_session',
        '/rest/v1/rpc/list_own_signed_in_devices',
      ]);
    },
  );

  for (final deletion in [false, true]) {
    test(
      'registration ${deletion ? 'deletion refusal' : 'real rejection'} is diagnosed',
      () async {
        registrationFailure = PostgrestException(
          code: deletion ? '55000' : '42501',
          message: deletion
              ? 'account_deletion_in_progress'
              : 'PRIVATE_REGISTRATION',
        );
        await expectLater(
          buildService().registerDevice(),
          throwsA(isA<PostgrestException>()),
        );
        expect(
          logLines.join(),
          contains(
            deletion
                ? 'event=subscription.device_registration.blocked'
                : 'event=subscription.device_registration.degraded',
          ),
        );
        expect(
          logLines.join(),
          contains(
            deletion
                ? 'errorCode=account_deletion_in_progress'
                : 'errorCode=subscription_permission_denied',
          ),
        );
        expect(
          logLines.join(),
          isNot(contains('performance.bounded_operation.failed')),
        );
        expect(logLines.join(), isNot(contains('PRIVATE_REGISTRATION')));
      },
    );
  }

  test(
    'portable analytics restore cannot clone two installation identities',
    () async {
      SharedPreferences.setMockInitialValues({
        'analytics_device_id': 'copied-backup-id',
      });
      final first = DeviceManagementService(
        supabase,
        installationIdentity: _identity('11111111-1111-4111-8111-111111111111'),
      );
      final restored = DeviceManagementService(
        supabase,
        installationIdentity: _identity('22222222-2222-4222-8222-222222222222'),
      );
      await first.registerDevice();
      await restored.registerDevice();
      await first.registerDevice();
      expect(registeredIds, [
        '11111111-1111-4111-8111-111111111111',
        '22222222-2222-4222-8222-222222222222',
        '11111111-1111-4111-8111-111111111111',
      ]);
      expect(
        (await SharedPreferences.getInstance()).getString(
          'analytics_device_id',
        ),
        'copied-backup-id',
      );
    },
  );

  test(
    'list failures reach the screen instead of becoming an empty list',
    () async {
      remoteResponse.complete(
        http.Response(
          '{"code":"503","message":"offline"}',
          503,
          headers: const {'content-type': 'application/json'},
        ),
      );
      await expectLater(
        buildService().getDevices(),
        throwsA(isA<PostgrestException>()),
      );
    },
  );

  test('missing server sign-out acknowledgement is not success', () async {
    remoteResponse.complete(
      http.Response(
        'false',
        200,
        headers: const {'content-type': 'application/json'},
      ),
    );
    await expectLater(
      buildService().deactivateDevice('device-2'),
      throwsStateError,
    );
  });

  test(
    'current-device marker comes from the session-bound server response',
    () {
      final device = DeviceInfo.fromJson({
        'id': 'row',
        'device_id': 'phone',
        'platform': 'android',
        'is_current_device': true,
      });
      expect(device.isCurrentDevice, isTrue);
    },
  );

  test('getDevices applies the injected bounded read deadline', () async {
    await expectLater(
      buildService().getDevices(),
      throwsA(
        isA<BoundedRemoteTimeout>().having(
          (error) => error.eventId,
          'eventId',
          LogEvents.subscriptionDeviceListTimedOut.id,
        ),
      ),
    );

    expect(
      logLines.where(
        (line) => line.contains(LogEvents.subscriptionDeviceListTimedOut.id),
      ),
      hasLength(1),
    );
  });

  test(
    'deactivateDevice applies the injected bounded write deadline',
    () async {
      await expectLater(
        buildService().deactivateDevice('device-2'),
        throwsA(
          isA<BoundedRemoteTimeout>().having(
            (error) => error.eventId,
            'eventId',
            LogEvents.subscriptionDeviceDeactivationTimedOut.id,
          ),
        ),
      );

      expect(
        logLines.where(
          (line) => line.contains(
            LogEvents.subscriptionDeviceDeactivationTimedOut.id,
          ),
        ),
        hasLength(1),
      );
    },
  );
}
