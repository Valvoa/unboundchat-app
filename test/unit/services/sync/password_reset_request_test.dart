// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/sync/sync_types.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart' show enumToken;
import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/password_recovery_sdk_fixture.dart';

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('sign-out then reset sends without an authenticated identity', () async {
    final fixture = RecoverySdkFixture();
    await fixture.initialize();
    addTearDown(fixture.close);
    await fixture.service.signOut();
    await fixture.service.dispose();
    fixture.service = fixture.buildService();
    expect(fixture.partition, isNull);
    expect(fixture.service.currentUser, isNull);
    expect(await fixture.storage.accessToken(), isNull);
    expect(
      await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
      isTrue,
    );
    final request = fixture.requests.singleWhere(
      (r) => r.url.path == '/auth/v1/recover',
    );
    expect(
      Uri.parse(
        request.url.queryParameters['redirect_to']!,
      ).resolve('/auth-callback/').toString(),
      'https://unboundchat.net/auth-callback/',
    );
    expect(fixture.service.currentUser, isNull);
  });

  test(
    'signed-out reset sends approved HTTPS redirect and updates password',
    () async {
      final fixture = RecoverySdkFixture();
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      expect(fixture.service.currentUser, isNull);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      final request = fixture.requests.singleWhere(
        (r) => r.url.path == '/auth/v1/recover',
      );
      expect(
        Uri.parse(
          request.url.queryParameters['redirect_to']!,
        ).resolve('/auth-callback/').toString(),
        'https://unboundchat.net/auth-callback/',
      );
      expect(fixture.service.currentUser, isNull);
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-recovery',
          ),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      final authority = fixture.service.capturePasswordRecoveryAuthority();
      expect(authority, isNotNull);
      expect(
        (await fixture.service.updatePasswordForRecovery(
          authority: authority!,
          password: 'fixture-new-password',
        )).success,
        isTrue,
      );
      expect(fixture.passwordUpdates, 1);
      final update = fixture.requests.singleWhere(
        (r) => r.url.path == '/auth/v1/user' && r.method == 'PUT',
      );
      expect(
        (jsonDecode(update.body) as Map<String, dynamic>)['password'],
        'fixture-new-password',
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-recovery',
          ),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
      expect(fixture.exchanges, 1);
      expect(fixture.service.currentUser?.id, 'candidate');
      expect(
        fixture.callbacks.recoveryState,
        OwnedAuthRecoveryState.unavailable,
      );
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
    },
  );

  test('recovery Save emits only the busy lease terminal', () async {
    final fixture = await _readyForSave();
    final lease = fixture.departures.tryBeginAccountReplacement()!;
    addTearDown(lease.release);
    final lines = _saveLogs();
    final result = await _save(fixture);
    expect(result.errorCode, 'sync_auth_in_progress');
    expect(fixture.passwordUpdates, 0);
    expect(lease.isActive, isTrue);
    final starts = lines.where(
      (line) =>
          line.contains('event=sync.authentication.started') &&
          line.contains('flow=password_update'),
    );
    final terminal = RegExp(
      r'event=sync\.authentication\.(ok|blocked|cancelled|failed|degraded|timed_out)\b',
    );
    expect(starts, isEmpty);
    final terminals = lines.where(terminal.hasMatch);
    expect(terminals, hasLength(1));
    expect(terminals.single, contains('event=sync.authentication.blocked'));
    expect(terminals.single, contains('reason=authentication_in_progress'));
    expect(lines.any((line) => line.contains('flow=password_update')), isFalse);
  });

  test(
    'recovery Save classifies legacy weak shape only at rejection status',
    () async {
      final lines = _saveLogs();
      for (final (status, errorCode, outcome, reason) in [
        (422, 'sync_auth_weak_password', 'blocked', 'weak_password'),
        (302, null, 'failed', 'outcome_unknown'),
        (503, null, 'failed', 'outcome_unknown'),
      ]) {
        final fixture = await _readyForSave();
        lines.clear();
        fixture.updateResponse = () => http.Response(
          jsonEncode({
            'msg': _saveMarker,
            'weak_password': {
              'reasons': ['length'],
            },
          }),
          status,
        );
        final result = await _save(fixture);
        expect(fixture.passwordUpdates, 1);
        expect(
          fixture.service.capturePasswordRecoveryAuthority(),
          status == 422 ? isNotNull : isNull,
        );
        expect(result.errorCode, errorCode);
        _expectSaveTerminal(
          lines,
          outcome: outcome,
          stage: 'sdk_await',
          reason: reason,
          providerCode: status == 422 ? 'weak_password' : null,
          status: status,
        );
      }
    },
  );

  test('recovery Save reports a claim failure before dispatch', () async {
    final fixture = await _readyForSave();
    final lines = _saveLogs();
    var claimWriteAttempted = false;
    fixture.secrets.beforeWrite = (key, _) async {
      if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
        claimWriteAttempted = true;
        throw StateError(_saveMarker);
      }
    };
    final result = await _save(fixture);
    expect(claimWriteAttempted, isTrue);
    expect(fixture.passwordUpdates, 0);
    expect(result.success, isFalse);
    expect(result.errorCode, isNull);
    expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
    expect(
      lines.any(
        (line) =>
            line.contains('flow=password_update') &&
            line.contains('reason=callback_storage_unavailable'),
      ),
      isTrue,
    );
    _expectSaveTerminal(
      lines,
      outcome: 'failed',
      stage: 'pre_dispatch',
      reason: 'callback_storage_unavailable',
    );
  });

  for (final (code, status, appCode) in [
    ('weak_password', 422, 'sync_auth_weak_password'),
    ('same_password', 422, 'sync_auth_provider_rejected'),
    ('reauthentication_needed', 400, 'sync_auth_provider_rejected'),
    ('reauthentication_not_valid', 400, 'sync_auth_provider_rejected'),
    ('insufficient_aal', 403, 'sync_auth_provider_rejected'),
    ('session_not_found', 403, 'sync_auth_session_rejected'),
    ('session_expired', 401, 'sync_auth_session_rejected'),
    ('over_request_rate_limit', 429, 'sync_auth_rate_limited'),
  ]) {
    test('recovery Save classifies structured $code refusal', () async {
      final fixture = await _readyForSave();
      final lines = _saveLogs();
      fixture.updateResponse = () => _updateRejection(status, code);
      final result = await _save(fixture);
      expect(fixture.passwordUpdates, 1);
      // Only weak and same password are refusals that reopen the form.
      final reopens = code == 'weak_password' || code == 'same_password';
      expect(
        fixture.service.capturePasswordRecoveryAuthority(),
        reopens ? isNotNull : isNull,
      );
      expect(
        (await fixture.storage.readCallbackIntent())?.phase.name,
        reopens ? 'recoveryReady' : 'claimed',
      );
      expect(result.errorCode, appCode);
      final refusal = (result as SyncPasswordUpdateRefused).refusal;
      expect(enumToken(refusal.name), code);
      _expectSaveTerminal(
        lines,
        outcome: 'blocked',
        stage: 'sdk_await',
        reason: code,
        providerCode: code,
        status: status,
      );
    });
  }

  for (final code in ['weak_password', 'same_password']) {
    test('recovery Save reopens the form after a $code refusal', () async {
      final fixture = await _readyForSave();
      final lines = _saveLogs();
      final ready = await fixture.storage.readCallbackIntent();
      fixture.updateResponse = () => _updateRejection(422, code);
      final authority = fixture.service.capturePasswordRecoveryAuthority()!;
      final refused = await fixture.service.updatePasswordForRecovery(
        authority: authority,
        password: _saveMarker,
      );
      expect(refused, isA<SyncPasswordUpdateRefused>());
      final restored = await fixture.storage.readCallbackIntent();
      expect(restored?.phase.name, 'recoveryReady');
      expect(restored?.instance, ready?.instance);
      expect(restored?.provedSessionDigest, ready?.provedSessionDigest);
      expect(restored?.previousSession, ready?.previousSession);
      expect(authority.isCurrent, isTrue);
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNotNull);
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.ready);
      _expectSaveTerminal(
        lines,
        outcome: 'blocked',
        stage: 'sdk_await',
        reason: code,
        providerCode: code,
        status: 422,
      );
      lines.clear();
      fixture.updateResponse = null;
      final retried = await fixture.service.updatePasswordForRecovery(
        authority: authority,
        password: _saveMarker,
      );
      expect(retried.success, isTrue);
      expect(fixture.passwordUpdates, 2);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        lines.where((line) => line.contains('flow=password_update')).last,
        contains('event=sync.authentication.ok'),
      );
    });
  }

  test('recovery Save keeps an expired refusal unavailable', () async {
    final fixture = await _readyForSave();
    final release = Completer<void>();
    fixture.updateRelease = release.future;
    fixture.updateResponse = () => _updateRejection(422, 'weak_password');
    final pending = _save(fixture);
    await fixture.updateEntered.future;
    fixture.now = fixture.now.add(const Duration(days: 2));
    release.complete();
    expect(await pending, isA<SyncPasswordUpdateRefused>());
    expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
    expect((await fixture.storage.readCallbackIntent())?.phase.name, 'claimed');
  });

  test(
    'recovery Save keeps the claim when the link expires mid-restore',
    () async {
      final fixture = await _readyForSave();
      fixture.updateResponse = () => _updateRejection(422, 'weak_password');
      fixture.secrets.beforeWrite = (key, raw) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey &&
            (jsonDecode(raw) as Map<String, dynamic>)['phase'] ==
                'recoveryReady') {
          // Every restore guard has passed; the operation ends during the write.
          fixture.now = fixture.now.add(const Duration(days: 2));
        }
      };
      final result = await _save(fixture);
      expect(
        (result as SyncPasswordUpdateRefused).refusal,
        SyncPasswordUpdateRefusal.weakPassword,
      );
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase.name,
        'claimed',
      );
    },
  );

  for (final (label, drift) in <(String, String)>[
    (
      'pending save',
      '${SecureAuthCallbackIntentStorage.candidateStorageKey}'
          '.save-pending.v1',
    ),
    ('candidate', SecureAuthCallbackIntentStorage.candidateStorageKey),
    ('changed canonical session', SecureSupabaseAuthStorage.sessionStorageKey),
  ]) {
    test('recovery Save keeps a refusal claimed after $label drift', () async {
      final fixture = await _readyForSave();
      final release = Completer<void>();
      fixture.updateRelease = release.future;
      fixture.updateResponse = () => _updateRejection(422, 'weak_password');
      final pending = _save(fixture);
      await fixture.updateEntered.future;
      // Storage-only drift: the intent and SDK session are still current.
      fixture.secrets.values[drift] = _saveMarker;
      release.complete();
      final result = await pending;
      expect(
        (result as SyncPasswordUpdateRefused).refusal,
        SyncPasswordUpdateRefusal.weakPassword,
      );
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase.name,
        'claimed',
      );
    });
  }

  test(
    'recovery Save keeps the refusal when reopening the form fails',
    () async {
      final fixture = await _readyForSave();
      final lines = _saveLogs();
      fixture.updateResponse = () => _updateRejection(422, 'weak_password');
      fixture.secrets.beforeWrite = (key, raw) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey &&
            (jsonDecode(raw) as Map<String, dynamic>)['phase'] ==
                'recoveryReady') {
          throw StateError(_saveMarker);
        }
      };
      final result = await _save(fixture);
      expect(fixture.passwordUpdates, 1);
      expect(
        (result as SyncPasswordUpdateRefused).refusal,
        SyncPasswordUpdateRefusal.weakPassword,
      );
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
      expect(
        fixture.callbacks.recoveryState,
        OwnedAuthRecoveryState.unavailable,
      );
      _expectSaveTerminal(
        lines,
        outcome: 'blocked',
        stage: 'sdk_await',
        reason: 'weak_password',
        providerCode: 'weak_password',
        status: 422,
      );
    },
  );

  for (final (label, response, outcome)
      in <(String, http.Response Function(), String)>[
        ('throw', () => throw const SocketException(_saveMarker), 'failed'),
        ('timeout', () => _updateRejection(408, 'same_password'), 'timed_out'),
        (
          'server error',
          () => _updateRejection(500, 'weak_password'),
          'failed',
        ),
        (
          'contradictory status',
          () => _updateRejection(429, 'same_password'),
          'failed',
        ),
        ('absent code', () => _updateRejection(422, null), 'failed'),
        ('unknown code', () => _updateRejection(422, _saveMarker), 'failed'),
        (
          'message only',
          () => http.Response('{"msg":"same_password"}', 422),
          'failed',
        ),
      ]) {
    test(
      'recovery Save keeps $label outcome unknown and prevents retry',
      () async {
        final fixture = await _readyForSave();
        final lines = _saveLogs();
        fixture.updateResponse = response;
        final authority = fixture.service.capturePasswordRecoveryAuthority()!;
        final result = await _save(fixture);
        expect(result.errorCode, isNull);
        expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
        final intent = await fixture.storage.readCallbackIntent();
        expect(intent?.phase.name, 'claimed');
        final firstSave = List<String>.of(lines);
        final repeat = await fixture.service.updatePasswordForRecovery(
          authority: authority,
          password: _saveMarker,
        );
        expect(repeat.success, isFalse);
        expect(fixture.passwordUpdates, 1);
        _expectSaveTerminal(
          firstSave,
          outcome: outcome,
          stage: 'sdk_await',
          reason: 'outcome_unknown',
        );
        _expectPreflightTerminal(lines.skip(firstSave.length));
      },
    );
  }

  test(
    'recovery Save reports an empty password as one preflight row',
    () async {
      final fixture = await _readyForSave();
      final lines = _saveLogs();
      final result = await fixture.service.updatePasswordForRecovery(
        authority: fixture.service.capturePasswordRecoveryAuthority()!,
        password: '',
      );
      expect(result.success, isFalse);
      expect(result.errorCode, isNull);
      expect(fixture.passwordUpdates, 0);
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNotNull);
      _expectPreflightTerminal(lines);
    },
  );

  test(
    'recovery Save preserves a refusal after foreign session replacement',
    () async {
      final fixture = await _readyForSave();
      final lines = _saveLogs();
      final release = Completer<void>();
      fixture.updateRelease = release.future;
      fixture.updateResponse = () => _updateRejection(422, 'same_password');
      final pending = _save(fixture);
      late final SyncAuthResult result;
      try {
        await fixture.updateEntered.future;
        await fixture.replaceWithForeignSession();
      } finally {
        release.complete();
        result = await pending;
      }
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
      expect(fixture.passwordUpdates, 1);
      expect(result.errorCode, 'sync_auth_provider_rejected');
      expect(
        (result as SyncPasswordUpdateRefused).refusal,
        SyncPasswordUpdateRefusal.samePassword,
      );
      _expectSaveTerminal(
        lines,
        outcome: 'blocked',
        stage: 'sdk_await',
        reason: 'same_password',
        providerCode: 'same_password',
        status: 422,
      );
    },
  );

  test(
    'recovery Save classifies canonical write failure as settlement',
    () async {
      final fixture = await _readyForSave();
      final lines = _saveLogs();
      var canonicalWriteAttempted = false;
      fixture.secrets.beforeWrite = (key, _) async {
        if (key == SecureSupabaseAuthStorage.sessionStorageKey) {
          canonicalWriteAttempted = true;
          throw const AuthApiException(
            _saveMarker,
            statusCode: '422',
            code: 'same_password',
          );
        }
      };
      final result = await _save(fixture);
      expect(fixture.passwordUpdates, 1);
      expect(canonicalWriteAttempted, isTrue);
      expect(result.success, isFalse);
      expect(result.errorCode, isNull);
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
      _expectSaveTerminal(
        lines,
        outcome: 'failed',
        stage: 'settlement',
        reason: 'settlement_failed',
      );
    },
  );

  for (final clear in [false, true]) {
    test(
      'typed password refusal preserves the later SDK event on cold boot (clear=$clear)',
      () async {
        final fixture = await _readyForSave();
        final lines = _saveLogs();
        final release = Completer<void>();
        fixture.updateRelease = release.future;
        fixture.updateResponse = () => _updateRejection(422, 'same_password');
        final saving = _save(fixture);
        String? expected;
        try {
          await fixture.updateEntered.future;
          if (clear) {
            await fixture.client.auth.signOut();
          } else {
            await fixture.replaceWithForeignSession();
            expected = jsonEncode(fixture.client.auth.currentSession!.toJson());
          }
          await Future<void>(() {});
          await fixture.storage.readCallbackIntent();
        } finally {
          release.complete();
        }
        final result = await saving;
        expect(fixture.passwordUpdates, 1);
        expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
        expect(
          fixture.callbacks.recoveryState,
          OwnedAuthRecoveryState.unavailable,
        );
        expect(
          (result as SyncPasswordUpdateRefused).refusal,
          SyncPasswordUpdateRefusal.samePassword,
        );
        _expectSaveTerminal(
          lines,
          outcome: 'blocked',
          stage: 'sdk_await',
          reason: 'same_password',
          providerCode: 'same_password',
          status: 422,
        );
        final restarted = _restartSaveStorage(fixture);
        expect(await restarted.accessToken() == expected, isTrue);
        expect(await restarted.readCallbackIntent(), isNull);
      },
    );
  }

  for (final afterCommit in [false, true]) {
    test(
      'pending SDK sign-out refuses Save settlement (after commit=$afterCommit)',
      () async {
        final fixture = await _readyForSave();
        final lines = _saveLogs();
        Future<void>? pending;
        if (afterCommit) {
          fixture.secrets.beforeWrite = (key, raw) async {
            if (key == SecureAuthCallbackIntentStorage.intentStorageKey &&
                (jsonDecode(raw) as Map<String, dynamic>)['phase'] ==
                    'committed') {
              pending = fixture.storage.removePersistedSession();
            }
          };
        }
        final release = Completer<void>();
        fixture.updateRelease = release.future;
        final saving = _save(fixture);
        try {
          await fixture.updateEntered.future;
          if (!afterCommit) pending = fixture.storage.removePersistedSession();
          await pending;
        } finally {
          release.complete();
        }
        final result = await saving;
        expect(pending, isNotNull);
        await pending;
        expect(fixture.passwordUpdates, 1);
        expect(result.success, isFalse);
        expect(result.errorCode, isNull);
        expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
        expect(
          fixture.callbacks.recoveryState,
          OwnedAuthRecoveryState.unavailable,
        );
        _expectSaveTerminal(
          lines,
          outcome: 'failed',
          stage: 'settlement',
          reason: 'settlement_failed',
        );
        final restarted = _restartSaveStorage(fixture);
        expect(await restarted.accessToken(), isNull);
        expect(await restarted.readCallbackIntent(), isNull);
      },
    );
  }

  test(
    'uncontested password Save survives a cold boot with the updated snapshot',
    () async {
      final fixture = await _readyForSave();
      fixture.changeUpdatedUserSnapshot = true;
      final original = await fixture.storage.accessToken();
      expect((await _save(fixture)).success, isTrue);
      expect(fixture.passwordUpdates, 1);
      final expected = jsonEncode(fixture.client.auth.currentSession!.toJson());
      expect(expected != original, isTrue);
      final restarted = _restartSaveStorage(fixture);
      expect(await restarted.accessToken() == expected, isTrue);
      expect(await restarted.readCallbackIntent(), isNull);
    },
  );

  for (final failure in [
    const SocketException('fixture offline'),
    http.ClientException('fixture offline'),
  ]) {
    test(
      'reset preserves network outcome for ${failure.runtimeType}',
      () async {
        final fixture = RecoverySdkFixture()..recoverError = failure;
        await fixture.initialize(signedOut: true);
        addTearDown(fixture.close);
        await expectLater(
          fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
          throwsA(
            isA<SyncReasonException>().having(
              (e) => e.reason,
              'reason',
              SyncStatusReason.networkErrorWillRetry,
            ),
          ),
        );
        expect(fixture.service.currentUser, isNull);
        expect(await fixture.storage.readCallbackIntent(), isNull);
        fixture.recoverError = null;
        expect(
          await fixture.service.sendPasswordResetEmail(
            'fixture@fixture.invalid',
          ),
          isTrue,
        );
      },
    );
  }

  test(
    'reset exposes rate limit without claiming the account is broken',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final fixture = RecoverySdkFixture()..recoverStatus = 429;
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      await expectLater(
        fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        throwsA(
          isA<AuthException>().having((e) => e.statusCode, 'status', '429'),
        ),
      );
      expect(fixture.service.currentUser, isNull);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        lines.any(
          (line) =>
              line.contains('stage=send_request') &&
              line.contains('statusCode=429'),
        ),
        isTrue,
      );
      expect(lines.join('\n'), isNot(contains('fixture@fixture.invalid')));
      expect(
        lines.join('\n'),
        isNot(contains('Fixture reset request rejected')),
      );
    },
  );

  test(
    'server failure does not become a network failure or sent confirmation',
    () async {
      final fixture = RecoverySdkFixture()..recoverStatus = 500;
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isFalse,
      );
      expect(fixture.service.currentUser, isNull);
      expect(await fixture.storage.readCallbackIntent(), isNull);
    },
  );

  for (final failure in [
    TimeoutException('fixture timeout'),
    const SocketException('Connection timed out'),
    http.ClientException('Connection timed out'),
  ]) {
    test(
      'SDK-wrapped reset timeout stays unknown: ${failure.runtimeType}',
      () async {
        final fixture = RecoverySdkFixture()..recoverError = failure;
        await fixture.initialize(signedOut: true);
        addTearDown(fixture.close);
        await expectLater(
          fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
          throwsA(isA<TimeoutException>()),
        );
        expect(fixture.service.currentUser, isNull);
      },
    );
  }

  for (final status in [408, 504]) {
    test('HTTP reset timeout $status stays unknown', () async {
      final fixture = RecoverySdkFixture()..recoverStatus = status;
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      await expectLater(
        fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        throwsA(isA<TimeoutException>()),
      );
      expect(fixture.service.currentUser, isNull);
    });
  }

  test(
    'unknown token outcome keeps its claim and cannot grant or retry',
    () async {
      final fixture = RecoverySdkFixture()
        ..tokenErrorCode = 'otp_expired'
        ..tokenErrorStatus = 500;
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-unknown',
          ),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );
      expect(fixture.service.currentUser, isNull);
      expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isFalse,
      );
    },
  );

  test(
    'unknown token outcome can be closed while its claim stays quarantined',
    () async {
      final fixture = RecoverySdkFixture()
        ..tokenErrorCode = 'otp_expired'
        ..tokenErrorStatus = 500;
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-unknown',
          ),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );
      expect(
        fixture.callbacks.recoveryState,
        OwnedAuthRecoveryState.unavailable,
      );
      final dismissal = fixture.service.capturePasswordRecoveryDismissal();
      if (dismissal == null) fail('Expected exact non-authorizing target');
      expect(await fixture.service.dismissPasswordRecovery(dismissal), isTrue);
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isFalse,
      );
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
    },
  );

  testWidgets('unopened reset expires quietly until a link is opened', (
    tester,
  ) async {
    var now = DateTime.now();
    var exchanges = 0;
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: 'fixture-reset-expiry',
      secretStore: RecoverySdkSecrets(),
      clock: () => now,
    );
    final callbacks = OwnedAuthCallbacks(
      storage: storage,
      currentUserId: () => null,
      clock: () => now,
      currentSessionDigest: () => null,
      hasRecoveryAdoptionProof: (_) => false,
      coldRecoveryHandler: (_, _) async {
        exchanges++;
        return OwnedAuthCallbackDisposition.unavailable;
      },
    );
    addTearDown(callbacks.dispose);
    final intent = await callbacks.prepare(
      AuthCallbackKind.passwordRecovery,
      expectedUserId: null,
      expiresAt: now.add(const Duration(minutes: 30)),
    );
    await storage.setItem(
      key: SecureAuthCallbackIntentStorage.verifierStorageKey,
      value: 'fixture-verifier/passwordRecovery',
    );
    await callbacks.arm(intent);
    callbacks.markPreparationSettled(intent);
    now = now.add(const Duration(minutes: 31));
    await tester.pump(const Duration(minutes: 31));
    await tester.pump();
    expect(callbacks.recoveryState, OwnedAuthRecoveryState.none);
    expect(await storage.readCallbackIntent(), isNull);
    expect(
      await callbacks.observe(
        Uri.parse('unboundchat://auth-callback?code=fixture-old'),
      ),
      OwnedAuthCallbackDisposition.ignored,
    );
    expect(callbacks.recoveryState, OwnedAuthRecoveryState.unavailable);
    expect(exchanges, 0);
  });

  for (final afterDeadline in [false, true]) {
    test(
      'definite rejection resumes origin after deadline=$afterDeadline',
      () async {
        final release = Completer<void>();
        final fixture = RecoverySdkFixture()
          ..tokenErrorCode = 'otp_expired'
          ..tokenRelease = release.future;
        await fixture.initialize();
        addTearDown(fixture.close);
        var resumes = 0;
        await fixture.departures.bind(
          owner: Object(),
          prepare: () async {},
          resume: () async {
            resumes++;
          },
        );
        expect(
          await fixture.service.sendPasswordResetEmail(
            'fixture@fixture.invalid',
          ),
          isTrue,
        );
        final result = fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-rejected',
          ),
        );
        await fixture.tokenEntered.future;
        if (afterDeadline) {
          fixture.now = fixture.now.add(const Duration(minutes: 31));
        }
        release.complete();
        expect(await result, OwnedAuthCallbackDisposition.refused);
        expect(resumes, 1);
        expect(fixture.service.currentUser?.id, 'origin');
        expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
        expect(
          await fixture.service.sendPasswordResetEmail(
            'fixture@fixture.invalid',
          ),
          isTrue,
        );
      },
    );
  }

  test('expired local link never exchanges and permits a new reset', () async {
    final fixture = RecoverySdkFixture();
    await fixture.initialize(signedOut: true);
    addTearDown(fixture.close);
    expect(
      await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
      isTrue,
    );
    fixture.now = fixture.now.add(const Duration(minutes: 31));
    expect(
      await fixture.callbacks.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=fixture-old'),
      ),
      OwnedAuthCallbackDisposition.expired,
    );
    expect(fixture.exchanges, 0);
    expect(fixture.service.currentUser, isNull);
    expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.unavailable);
    final dismissal = fixture.service.capturePasswordRecoveryDismissal();
    expect(dismissal, isNotNull);
    expect(await fixture.service.dismissPasswordRecovery(dismissal!), isTrue);
    expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
    expect(
      await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
      isTrue,
    );
  });

  for (final rejection in ['otp_expired', 'flow_state_not_found']) {
    test(
      'server rejects expired or reused $rejection without granting a session',
      () async {
        final fixture = RecoverySdkFixture()..tokenErrorCode = rejection;
        await fixture.initialize(signedOut: true);
        addTearDown(fixture.close);
        expect(
          await fixture.service.sendPasswordResetEmail(
            'fixture@fixture.invalid',
          ),
          isTrue,
        );
        expect(
          await fixture.callbacks.observe(
            fixture.callbackUri(
              'unboundchat://auth-callback?code=fixture-spent',
            ),
          ),
          OwnedAuthCallbackDisposition.refused,
        );
        expect(fixture.service.currentUser, isNull);
        expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
        expect(await fixture.storage.accessToken(), isNull);
        expect(
          fixture.callbacks.recoveryState,
          OwnedAuthRecoveryState.unavailable,
        );
        expect(
          await fixture.service.sendPasswordResetEmail(
            'fixture@fixture.invalid',
          ),
          isTrue,
        );
      },
    );
  }

  test(
    'expired provider redirect gives a visible retry path without exchange',
    () async {
      final fixture = RecoverySdkFixture();
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?error=access_denied&error_code=otp_expired&error_description=fixture',
          ),
        ),
        OwnedAuthCallbackDisposition.expired,
      );
      expect(fixture.exchanges, 0);
      expect(fixture.service.currentUser, isNull);
      expect(
        fixture.callbacks.recoveryState,
        OwnedAuthRecoveryState.unavailable,
      );
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
    },
  );

  test(
    'malformed recovery codes show retry without spending the pending request',
    () async {
      final fixture = RecoverySdkFixture();
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      for (final query in [
        'code=%zz',
        'code=a+b',
        'code=a%26b',
        'code=a&code=b',
        'access_token=fixture',
      ]) {
        expect(
          await fixture.callbacks.observe(
            fixture.callbackUri('unboundchat://auth-callback?$query'),
          ),
          OwnedAuthCallbackDisposition.ignored,
        );
        expect(fixture.exchanges, 0);
        expect(fixture.service.currentUser, isNull);
        expect(
          fixture.callbacks.recoveryState,
          OwnedAuthRecoveryState.unavailable,
        );
      }
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=fixture-valid'),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.ready);
    },
  );

  test(
    'links without a local request show retry and Close without a session',
    () async {
      final fixture = RecoverySdkFixture();
      await fixture.initialize(signedOut: true);
      addTearDown(fixture.close);
      for (final query in [
        'code=fixture-spent',
        'code=%zz',
        'error=access_denied&error_code=otp_expired',
      ]) {
        expect(
          await fixture.callbacks.observe(
            fixture.callbackUri('unboundchat://auth-callback?$query'),
          ),
          OwnedAuthCallbackDisposition.ignored,
        );
        expect(
          fixture.callbacks.recoveryState,
          OwnedAuthRecoveryState.unavailable,
        );
        expect(fixture.service.currentUser, isNull);
        expect(fixture.exchanges, 0);
        final dismissal = fixture.service.capturePasswordRecoveryDismissal();
        expect(dismissal, isNotNull);
        expect(
          await fixture.service.dismissPasswordRecovery(dismissal!),
          isTrue,
        );
        expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
      }
      await fixture.callbacks.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=fixture-absent'),
      );
      final oldDismissal = fixture.service.capturePasswordRecoveryDismissal();
      expect(oldDismissal, isNotNull);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.service.dismissPasswordRecovery(oldDismissal!),
        isFalse,
      );
      expect(await fixture.storage.readCallbackIntent(), isNotNull);
    },
  );
}

const _saveMarker = 'fixture-sensitive-password-update';

SecureSupabaseAuthStorage _restartSaveStorage(RecoverySdkFixture fixture) =>
    SecureSupabaseAuthStorage(
      legacySessionKey: fixture.storage.legacySessionKey,
      secretStore: fixture.secrets,
      clock: fixture.storage.authCallbackNow,
    );

Future<RecoverySdkFixture> _readyForSave() async {
  final fixture = RecoverySdkFixture();
  await fixture.initialize(signedOut: true);
  addTearDown(fixture.close);
  await fixture.ready();
  return fixture;
}

http.Response _updateRejection(int status, String? code) => http.Response(
  jsonEncode({'error_code': ?code, 'msg': _saveMarker}),
  status,
);

List<String> _saveLogs() {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return lines;
}

void _expectSaveTerminal(
  List<String> lines, {
  required String outcome,
  required String stage,
  required String reason,
  String? providerCode,
  int? status,
}) {
  final events = lines.where(
    (line) =>
        line.contains('event=sync.authentication.') &&
        line.contains('flow=password_update'),
  );
  final starts = events.where(
    (line) => line.contains('authentication.started'),
  );
  final terminals = events.where((line) => !starts.contains(line));
  final id = RegExp(r'operationId=[0-9]+');
  expect(starts, hasLength(1));
  expect(terminals, hasLength(1));
  final attempt = id.stringMatch(starts.single);
  final terminal = terminals.single;
  expect(attempt, isNotNull);
  expect(id.stringMatch(terminal), attempt);
  expect(terminal, contains('event=sync.authentication.$outcome'));
  expect(terminal, contains('stage=$stage'));
  expect(terminal, contains('reason=$reason'));
  expect(terminal, matches(r'elapsedMs=[0-9]+'));
  expect(terminal, contains('errorCode='));
  if (outcome != 'cancelled') expect(terminal, contains('failureType='));
  expect(
    terminal,
    providerCode == null
        ? isNot(contains('providerCode='))
        : contains('providerCode=$providerCode'),
  );
  if (status != null) expect(terminal, contains('statusCode=$status'));
  expect(lines.join('\n'), isNot(contains(_saveMarker)));
}

void _expectPreflightTerminal(Iterable<String> lines) {
  final row = lines.where((line) => line.contains('flow=password_update'));
  expect(row, hasLength(1));
  expect(row.single, contains('event=sync.authentication.cancelled'));
  expect(row.single, contains('stage=preflight'));
  expect(row.single, contains('reason=recovery_unavailable'));
  expect(row.single, isNot(contains('operationId=')));
}

Future<SyncAuthResult> _save(RecoverySdkFixture fixture) =>
    fixture.service.updatePasswordForRecovery(
      authority: fixture.service.capturePasswordRecoveryAuthority()!,
      password: _saveMarker,
    );
