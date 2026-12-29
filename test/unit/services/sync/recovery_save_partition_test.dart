// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_public_key.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../helpers/password_recovery_sdk_fixture.dart';
import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RecoverySdkFixture fixture;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    fixture = RecoverySdkFixture();
    await fixture.initialize();
    addTearDown(fixture.close);
    await fixture.ready();
  });

  test(
    'held recovery Save reconciles the replacement account with its own bearer',
    () async {
      final logs = captureServiceFailureLogs();
      final release = Completer<void>();
      fixture.updateRelease = release.future;
      final auth = fixture.client.auth;
      final a = auth.currentSession!;
      final reconciled = <(String?, String?)>[];
      final followedIds = <String?>[];
      final ids = auth.onAuthStateChange.map((s) => s.session?.user.id);
      final settled = fixture.departures.deferDuringAccountReplacement(
        ids.distinct(),
        currentUserId: () {
          final id = auth.currentUser?.id;
          reconciled.add((id, auth.currentSession?.accessToken));
          return id;
        },
      );
      addTearDown(settled.listen(followedIds.add).cancel);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await pumpEventQueue();
      final save = _save(fixture.service);
      await fixture.updateEntered.future;
      await fixture.replaceWithForeignSession();
      final b = auth.currentSession!;
      final bBearer = b.accessToken;
      await pumpEventQueue();
      reconciled.clear();
      followedIds.clear();
      release.complete();
      expect(await save, isFalse);
      await pumpEventQueue();
      expect(reconciled, [('foreign', bBearer)]);
      expect(followedIds, ['foreign']);
      expect(fixture.passwordUpdates, 1);
      final put = fixture.requests.singleWhere((r) => r.method == 'PUT');
      expect(put.headers['authorization'], 'Bearer ${a.accessToken}');
      expect(auth.currentSession?.toJson(), b.toJson());
      _expectCancelled(logs, 'settlement');
    },
  );

  test('fresh Save sends one PUT and installs the proved bytes', () async {
    fixture.changeUpdatedUserSnapshot = true;
    final client = fixture.client;
    final a = client.auth.currentSession!;
    final requestCount = fixture.requests.length;
    expect(await _save(fixture.service), isTrue);
    final put = fixture.requests.skip(requestCount).single;
    expect((put.method, put.url.path), ('PUT', '/auth/v1/user'));
    expect(put.headers['authorization'], 'Bearer ${a.accessToken}');
    final installed = client.auth.currentSession!;
    expect(installed.user.userMetadata?['fixture_password_revision'], 1);
    final payload = jsonEncode(a.copyWith(user: installed.user).toJson());
    expect(Session.fromJson(jsonDecode(payload)), isNotNull);
    expect(jsonEncode(installed.toJson()), payload);
    expect(await fixture.storage.accessToken(), payload);
    expect(await client.rpc('is_own_sync_encryption_reset_pending'), false);
  });
  for (final registered in [true, false]) {
    final mode = registered ? 'inside the expiry margin' : 'without transport';
    test('Save $mode', () async {
      final logs = captureServiceFailureLogs();
      final borrowed = requireSupabaseAuthTransport(fixture.client);
      final inner = _CloseTrackingClient(borrowed);
      final transport = SupabasePublicKeyClient(borrowed.key, inner);
      final client = SupabaseClient(
        'https://fixture.invalid',
        transport.key.value,
        httpClient: transport,
        authOptions: const AuthClientOptions(autoRefreshToken: false),
      );
      addTearDown(client.dispose);
      final seed = (await fixture.storage.accessToken())!;
      await client.auth.setInitialSession(seed);
      if (registered) registerSupabaseAuthTransport(client, transport);
      final service = SyncAuthService(
        supabaseClient: client,
        ownedAuthCallbacks: fixture.callbacks,
        authCallbackStorage: fixture.storage,
      );
      addTearDown(service.dispose);
      final a = client.auth.currentSession!;
      a.expiresAt = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 10;
      final requestCount = fixture.requests.length;
      expect(await _save(service), registered);
      final delta = fixture.requests.skip(requestCount);
      expect(inner.closeCalls, 0);
      if (registered) {
        expect(a.isExpired, isTrue);
        final put = delta.single;
        expect((put.method, put.url.path), ('PUT', '/auth/v1/user'));
        expect(put.headers['authorization'], 'Bearer ${a.accessToken}');
      } else {
        expect(delta, isEmpty);
        final events = logs.where(
          (line) => line.contains('flow=password_update'),
        );
        expect(events.last, contains('event=sync.authentication.failed'));
        expect(events.last, contains('stage=pre_dispatch'));
        expect(events.last, contains('reason=callback_storage_unavailable'));
      }
    });
  }
}

Future<bool> _save(SyncAuthService service) {
  final form = service.capturePasswordRecoveryAuthority()!;
  addTearDown(form.close);
  return service
      .updatePasswordForRecovery(authority: form, password: 'fixture-password')
      .then((result) => result.success);
}

final class _CloseTrackingClient extends http.BaseClient {
  _CloseTrackingClient(this.delegate);

  final SupabasePublicKeyClient delegate;
  int closeCalls = 0;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      delegate.send(request);

  @override
  void close() => closeCalls++;
}

void _expectCancelled(List<String> logs, String stage) {
  final events = logs.where((log) => log.contains('flow=password_update'));
  expect(events, hasLength(2));
  expect(events.first, contains('event=sync.authentication.started'));
  expect(events.last, contains('event=sync.authentication.cancelled'));
  expect(events.last, contains('stage=$stage'));
  expect(events.last, contains('reason=recovery_unavailable'));
  final id = RegExp(r'operationId=[0-9]+').stringMatch(events.first)!;
  expect(events.last, matches('$id\\b'));
}
