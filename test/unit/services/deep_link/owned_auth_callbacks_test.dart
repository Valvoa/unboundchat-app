// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import '../../../helpers/service_failure_logs.dart';

final class _SecretStore implements SupabaseAuthSecretStore {
  final values = <String, String>{};
  final phases = <String>[];
  Future<void> Function(String key)? beforeRead;
  Future<void> Function(String key)? beforeDelete;
  Completer<void>? readyWriteEntered;
  Completer<void>? readyWriteRelease;
  @override
  Future<String?> read(String key) async {
    final captured = values[key];
    await beforeRead?.call(key);
    return captured;
  }

  @override
  Future<void> write(String key, String value) async {
    if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
      final decoded = jsonDecode(value) as Map<String, dynamic>;
      if (decoded['phase'] == 'ready' && readyWriteRelease != null) {
        readyWriteEntered?.complete();
        await readyWriteRelease?.future;
      }
      phases.add(decoded['phase'] as String);
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    await beforeDelete?.call(key);
    values.remove(key);
  }
}

final class _Harness {
  _Harness({_SecretStore? secrets}) : secrets = secrets ?? _SecretStore() {
    storage = SecureSupabaseAuthStorage(
      legacySessionKey: 'fixture-session',
      secretStore: this.secrets,
    );
  }
  final _SecretStore secrets;
  late final SecureSupabaseAuthStorage storage;
  String? user = 'origin';
  String? partitionUser = 'origin';
  String? currentSession;
  DateTime now = DateTime.now();
  OwnedAuthCallbacks coordinator(OwnedAuthCallbackHandler cold) =>
      OwnedAuthCallbacks(
        storage: storage,
        currentUserId: () => user,
        clock: () => now,
        currentSessionDigest: () => currentSession == null
            ? null
            : sha256.convert(utf8.encode(currentSession!)).toString(),
        hasRecoveryAdoptionProof: (candidate) =>
            user == candidate && partitionUser == candidate,
        coldRecoveryHandler: cold,
      );
  Uri callbackUri(String address) {
    final raw =
        secrets.values[SecureAuthCallbackIntentStorage.intentStorageKey];
    final uri = Uri.parse(address);
    if (raw == null) return uri;
    final instance = (jsonDecode(raw) as Map)['instance'];
    final state = sha256
        .convert('auth_callback_state:$instance'.codeUnits)
        .toString();
    return uri.replace(query: '${uri.query}&state=$state');
  }

  Future<OwnedAuthIntent> ready(
    OwnedAuthCallbacks owner,
    AuthCallbackKind kind, {
    OwnedAuthCallbackHandler? handler,
    bool settled = true,
  }) async {
    final intent = await owner.prepare(
      kind,
      expectedUserId: user,
      expiresAt: now.add(const Duration(hours: 1)),
      warmHandler: handler,
    );
    await storage.setItem(
      key: SecureAuthCallbackIntentStorage.verifierStorageKey,
      value: kind == AuthCallbackKind.passwordRecovery
          ? 'fixture-verifier/passwordRecovery'
          : 'fixture-verifier',
    );
    await owner.arm(intent);
    if (settled) owner.markPreparationSettled(intent);
    return intent;
  }
}

String _candidateSnapshot({String refresh = 'fixture-refresh'}) => jsonEncode({
  'access_token': 'fixture-candidate',
  'refresh_token': refresh,
  'token_type': 'bearer',
  'user': {
    'id': 'candidate',
    'aud': 'authenticated',
    'created_at': '',
    'app_metadata': <String, Object?>{},
    'user_metadata': <String, Object?>{},
  },
});

Future<void> _makeRecoveryReady(
  _Harness fixture,
  OwnedAuthCallbacks owner,
) async {
  await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
  expect(
    await owner.observe(
      fixture.callbackUri('unboundchat://auth-callback?code=fixture-recovery'),
    ),
    OwnedAuthCallbackDisposition.recoveryReady,
  );
}

Future<OwnedAuthCallbackDisposition> _proveRecovery(
  _Harness fixture,
  OwnedAuthCallbacks owner,
  OwnedAuthIntent intent,
) async {
  final claimed = await owner.claimOwned(intent);
  fixture.user = 'candidate';
  fixture.partitionUser = 'candidate';
  fixture.currentSession = _candidateSnapshot();
  await fixture.storage.completeRecoveryIntent(
    claimed,
    userId: 'candidate',
    serializedSession: fixture.currentSession!,
    isCurrent: () => owner.isActive(intent),
  );
  return OwnedAuthCallbackDisposition.recoveryReady;
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final pending in [false, true]) {
    for (final endpoint in [
      'https://auth-callback',
      'unboundchat://PRIVATE_UNKNOWN_HOST',
      'unboundchat://auth-callback/PRIVATE_UNKNOWN_PATH',
      'unboundchat://auth-callback/x',
      'unboundchat://PRIVATE_USER@auth-callback',
      'unboundchat://auth-callback:80',
    ]) {
      test(
        'foreign endpoint is logged and ignored (pending=$pending, $endpoint)',
        () async {
          final logs = captureServiceFailureLogs();
          final fixture = _Harness();
          var effects = 0;
          final owner = fixture.coordinator((_, _) async {
            effects++;
            return OwnedAuthCallbackDisposition.completed;
          });
          addTearDown(owner.dispose);
          if (pending) {
            await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
          }
          final before = owner.recoveryState;
          expect(
            await owner.observe(
              fixture.callbackUri('$endpoint?code=PRIVATE_CODE'),
            ),
            OwnedAuthCallbackDisposition.ignored,
          );
          expect(effects, 0);
          expect(owner.recoveryState, before);
          expect(
            logs,
            contains(
              allOf(
                contains('event=sync.authentication.blocked'),
                contains('reason=callback_endpoint_invalid'),
                contains('errorCode=sync_auth_callback_rejected'),
                contains('errorRuntimeType='),
              ),
            ),
          );
          expect(logs.join(), isNot(contains('PRIVATE_')));
          expect(logs.join(), isNot(contains(endpoint)));
        },
      );
    }
  }

  test(
    'Windows root-path recovery link is admitted like the slashless link',
    () async {
      final outcomes = <String, Object?>{};
      for (final endpoint in [
        'unboundchat://auth-callback',
        'unboundchat://auth-callback/',
      ]) {
        final logs = captureServiceFailureLogs();
        final fixture = _Harness();
        String? received;
        late OwnedAuthCallbacks owner;
        owner = fixture.coordinator((intent, code) async {
          received = code;
          return _proveRecovery(fixture, owner, intent);
        });
        final intent = await fixture.ready(
          owner,
          AuthCallbackKind.passwordRecovery,
        );
        final disposition = await owner.observe(
          fixture.callbackUri('$endpoint?code=recovery'),
        );
        outcomes[endpoint] = (
          disposition,
          owner.recoveryState,
          identical(owner.recoveryAuthority, intent),
          received,
        );
        expect(logs.join(), isNot(contains('callback_endpoint_invalid')));
        await owner.dispose();
      }
      expect(outcomes.values.toSet(), {
        (
          OwnedAuthCallbackDisposition.recoveryReady,
          OwnedAuthRecoveryState.ready,
          true,
          'recovery',
        ),
      });
    },
  );

  test('ownerless callback reports why recovery cannot continue', () async {
    final logs = captureServiceFailureLogs();
    final fixture = _Harness();
    final owner = fixture.coordinator(
      (intent, code) async => throw StateError('unexpected exchange'),
    );
    addTearDown(owner.dispose);
    expect(
      await owner.observe(
        Uri.parse('unboundchat://auth-callback?code=PRIVATE_CANARY'),
      ),
      OwnedAuthCallbackDisposition.ignored,
    );
    expect(owner.recoveryState, OwnedAuthRecoveryState.unavailable);
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.blocked'),
          contains('reason=callback_owner_missing'),
          contains('errorCode=sync_auth_callback_rejected'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
  });

  for (final entry in {
    'otp_expired': (
      'link_expired_or_used',
      OwnedAuthCallbackDisposition.expired,
    ),
    'flow_state_expired': (
      'link_expired',
      OwnedAuthCallbackDisposition.expired,
    ),
    'flow_state_not_found': (
      'link_flow_missing_or_used',
      OwnedAuthCallbackDisposition.refused,
    ),
    'bad_code_verifier': (
      'pkce_verifier_mismatch',
      OwnedAuthCallbackDisposition.refused,
    ),
  }.entries) {
    test(
      'provider ${entry.key} logs its reason without exchanging a code',
      () async {
        final logs = captureServiceFailureLogs();
        final fixture = _Harness();
        var exchanges = 0;
        final owner = fixture.coordinator((intent, code) async {
          exchanges++;
          return OwnedAuthCallbackDisposition.unavailable;
        });
        addTearDown(owner.dispose);
        await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
        expect(
          await owner.observe(
            fixture.callbackUri(
              'unboundchat://auth-callback?error=access_denied'
              '&error_code=${entry.key}&error_description=PRIVATE_CANARY',
            ),
          ),
          entry.value.$2,
        );
        expect(exchanges, 0);
        expect(owner.recoveryState, OwnedAuthRecoveryState.unavailable);
        expect(await fixture.storage.readCallbackIntent(), isNull);
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.authentication.blocked'),
              contains('stage=callback_dispatch'),
              contains('reason=${entry.value.$1}'),
              contains('errorCode=sync_auth_callback_rejected'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
      },
    );
  }

  test(
    'dispatcher exceptions are logged without exposing callback payload',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _Harness();
      final owner = fixture.coordinator((intent, code) async {
        throw StateError('PRIVATE_CANARY');
      });
      addTearDown(owner.dispose);
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      expect(
        await owner.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=PRIVATE_CANARY',
          ),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.failed'),
            contains('stage=callback_dispatch'),
            contains('errorCode=sync_auth_listener_failed'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
    },
  );

  test('dispatcher deadline reports an unknown outcome', () async {
    final logs = captureServiceFailureLogs();
    final fixture = _Harness();
    final owner = fixture.coordinator((intent, code) async {
      throw TimeoutException('PRIVATE_CANARY');
    });
    addTearDown(owner.dispose);
    await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
    expect(
      await owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=PRIVATE_CANARY'),
      ),
      OwnedAuthCallbackDisposition.unavailable,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.timed_out'),
          contains('stage=callback_dispatch'),
          contains('errorCode=sync_auth_outcome_unknown'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
  });

  test(
    'foreign malformed implicit duplicate and oversized links preserve valid intent',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _Harness();
      var effects = 0;
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        await owner.claimOwned(intent);
        effects++;
        expect(code, 'accepted');
        return OwnedAuthCallbackDisposition.completed;
      });
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      final malformed = <String>[
        'https://auth-callback?code=canary',
        'unboundchat://other?code=canary',
        'unboundchat://user@auth-callback?code=canary',
        'unboundchat://auth-callback:80?code=canary',
        'unboundchat://auth-callback/x?code=canary',
        'unboundchat://auth-callback?code=canary#',
        'unboundchat://auth-callback?access_token=canary',
        'unboundchat://auth-callback?code=canary&refresh_token=canary',
        'unboundchat://auth-callback?code=canary&token_hash=canary',
        'unboundchat://auth-callback?code=canary&type=recovery',
        'unboundchat://auth-callback?code=canary&state=canary',
        'unboundchat://auth-callback?code=canary&error=access_denied',
        'unboundchat://auth-callback?code=a&code=b',
        'unboundchat://auth-callback?code=a&%63ode=b',
        'unboundchat://auth-callback?code=',
        'unboundchat://auth-callback?code=a%00b',
        'unboundchat://auth-callback?code=a%7Fb',
        'unboundchat://auth-callback?code=${'x' * 4097}',
        'unboundchat://auth-callback?${'x' * 8192}=canary',
        'unboundchat://auth-callback?error=access_denied&error=other',
      ];
      for (final link in malformed) {
        expect(
          await owner.observe(fixture.callbackUri(link)),
          OwnedAuthCallbackDisposition.ignored,
        );
        expect(effects, 0);
      }
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.blocked'),
            contains('reason=callback_payload_invalid'),
            contains('errorCode=sync_auth_callback_rejected'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(
        await owner.observe(
          fixture.callbackUri('UNBOUNDCHAT://AUTH-CALLBACK?code=accepted'),
        ),
        OwnedAuthCallbackDisposition.completed,
      );
      expect(effects, 1);
      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=accepted'),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
      await owner.dispose();
    },
  );

  test(
    'provider cancellation and refusal are categorical and never exchange',
    () async {
      for (final providerError in ['access_denied', 'provider_failure']) {
        final fixture = _Harness();
        var effects = 0;
        final owner = fixture.coordinator((intent, code) async {
          effects++;
          return OwnedAuthCallbackDisposition.completed;
        });
        await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
        final result = await owner.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?error=$providerError&error_code=fixture&error_description=canary-private-description',
          ),
        );
        expect(
          result,
          providerError == 'access_denied'
              ? OwnedAuthCallbackDisposition.cancelled
              : OwnedAuthCallbackDisposition.refused,
        );
        expect(result.toString(), isNot(contains('canary')));
        expect(effects, 0);
        expect(await fixture.storage.readCallbackIntent(), isNull);
        await owner.dispose();
      }
    },
  );

  test(
    'no owner wrong account and expiry reject before actual handler',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _Harness();
      var effects = 0;
      final owner = fixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      var uri = fixture.callbackUri('unboundchat://auth-callback?code=canary');
      expect(await owner.observe(uri), OwnedAuthCallbackDisposition.ignored);
      final intent = await fixture.ready(
        owner,
        AuthCallbackKind.passwordRecovery,
      );
      uri = fixture.callbackUri('unboundchat://auth-callback?code=canary');
      fixture.user = 'other';
      expect(await owner.observe(uri), OwnedAuthCallbackDisposition.ignored);
      fixture.user = 'origin';
      fixture.now = fixture.now.add(const Duration(hours: 2));
      expect(await owner.observe(uri), OwnedAuthCallbackDisposition.expired);
      expect(effects, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.blocked'),
            contains('stage=callback_admission'),
            contains('reason=link_expired'),
            contains('errorCode=sync_auth_callback_rejected'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      await owner.abandon(intent);
      await owner.dispose();
    },
  );

  test(
    'one cold initial link and warm duplicate select the same held handler',
    () async {
      final fixture = _Harness();
      final originating = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.unavailable,
      );
      await fixture.ready(originating, AuthCallbackKind.passwordRecovery);
      final coldFixture = _Harness(secrets: fixture.secrets);
      final entered = Completer<void>();
      final release = Completer<void>();
      var effects = 0;
      late OwnedAuthCallbacks owner;
      owner = coldFixture.coordinator((intent, code) async {
        await owner.claimOwned(intent);
        expect(fixture.secrets.phases.last, 'claimed');
        effects++;
        entered.complete();
        await release.future;
        return OwnedAuthCallbackDisposition.completed;
      });
      await owner.recover();
      final initial = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=initial'),
      );
      final duplicate = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=duplicate'),
      );
      expect(duplicate, same(initial));
      await entered.future;
      expect(effects, 1);
      expect(
        await owner.observe(Uri.parse('https://foreign?code=canary')),
        OwnedAuthCallbackDisposition.ignored,
      );
      release.complete();
      expect(await initial, OwnedAuthCallbackDisposition.completed);
      expect(await duplicate, OwnedAuthCallbackDisposition.completed);
      await owner.dispose();
    },
  );

  test(
    'early preparing recovery waits for actual arm and settled notification',
    () async {
      final fixture = _Harness();
      var effects = 0;
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        await owner.claimOwned(intent);
        effects++;
        expect(code, 'early');
        return OwnedAuthCallbackDisposition.completed;
      });
      final intent = await owner.prepare(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: 'origin',
        expiresAt: fixture.now.add(const Duration(hours: 1)),
      );
      final observed = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=early'),
      );
      final duplicate = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=late'),
      );
      expect(duplicate, same(observed));
      await _turn();
      expect(effects, 0);
      await fixture.storage.setItem(
        key: SecureAuthCallbackIntentStorage.verifierStorageKey,
        value: 'fixture-verifier/passwordRecovery',
      );
      await owner.arm(intent);
      await _turn();
      expect(effects, 0);
      owner.markPreparationSettled(intent);
      expect(await observed, OwnedAuthCallbackDisposition.completed);
      expect(effects, 1);
      await owner.dispose();
    },
  );

  test(
    'a provider error notifies its selection before retirement completes',
    () async {
      final fixture = _Harness();
      final owner = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.unavailable,
      );
      addTearDown(owner.dispose);
      final notices = <String>[];
      final intent = await owner.prepare(
        AuthCallbackKind.google,
        expectedUserId: fixture.user,
        expiresAt: fixture.now.add(const Duration(hours: 1)),
        warmHandler: (intent, code) async {
          notices.add('handler');
          return OwnedAuthCallbackDisposition.completed;
        },
        onSelected: () => notices.add('selected'),
      );
      await fixture.storage.setItem(
        key: SecureAuthCallbackIntentStorage.verifierStorageKey,
        value: 'fixture-verifier',
      );
      await owner.arm(intent);
      final retiring = Completer<void>();
      final release = Completer<void>();
      // Runs before disposal, which joins the held retirement.
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      fixture.secrets.beforeDelete = (key) async {
        if (key != SecureAuthCallbackIntentStorage.intentStorageKey) return;
        notices.add('retiring');
        if (!retiring.isCompleted) retiring.complete();
        await release.future;
      };
      final outcome = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?error=server_error'),
      );
      await retiring.future;
      expect(notices, ['selected', 'retiring']);
      release.complete();
      expect(await outcome, OwnedAuthCallbackDisposition.refused);
      expect(notices, ['selected', 'retiring']);
    },
  );

  test(
    'claim occurs inside held lease and disposal joins actual exchange',
    () async {
      final fixture = _Harness();
      final lease = Completer<void>();
      final exchanged = Completer<void>();
      final release = Completer<void>();
      var effects = 0;
      late OwnedAuthCallbacks owner;
      Future<OwnedAuthCallbackDisposition> handler(
        OwnedAuthIntent intent,
        String code,
      ) async {
        await lease.future;
        await owner.claimOwned(intent);
        expect(fixture.secrets.phases.last, 'claimed');
        effects++;
        exchanged.complete();
        await release.future;
        expect(owner.isOwned(intent), isFalse);
        return OwnedAuthCallbackDisposition.completed;
      }

      owner = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      final intent = await fixture.ready(
        owner,
        AuthCallbackKind.google,
        handler: handler,
      );
      final observed = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=warm'),
      );
      await _turn();
      expect(fixture.secrets.phases.last, 'ready');
      expect(effects, 0);
      lease.complete();
      await exchanged.future;
      var disposed = false;
      final disposal = owner.dispose().then((_) => disposed = true);
      await _turn();
      expect(disposed, isFalse);
      expect(owner.isOwned(intent), isFalse);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      release.complete();
      expect(await observed, OwnedAuthCallbackDisposition.unavailable);
      await disposal;
      expect(disposed, isTrue);
      expect(effects, 1);
      // Retaining the claimed journal is necessary for cold rollback.
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
    },
  );

  test(
    'account change while waiting for lease prevents token effect',
    () async {
      final fixture = _Harness();
      final lease = Completer<void>();
      var effects = 0;
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        await lease.future;
        await owner.claimOwned(intent);
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      final observed = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=canary'),
      );
      fixture.user = 'other';
      lease.complete();
      expect(await observed, OwnedAuthCallbackDisposition.unavailable);
      expect(effects, 0);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.ready,
      );
      await owner.dispose();
    },
  );

  test(
    'kind mismatch and foreign intent cannot claim or start effects',
    () async {
      final fixture = _Harness();
      var effects = 0;
      final owner = fixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      final intent = await owner.prepare(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: 'origin',
        expiresAt: fixture.now.add(const Duration(hours: 1)),
      );
      await fixture.storage.setItem(
        key: SecureAuthCallbackIntentStorage.verifierStorageKey,
        value: 'google-fixture-verifier',
      );
      await expectLater(
        owner.arm(intent),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      final other = _Harness();
      final foreignOwner = other.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      final foreign = await other.ready(
        foreignOwner,
        AuthCallbackKind.passwordRecovery,
      );
      await expectLater(
        owner.claimOwned(foreign),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(effects, 0);
      await owner.dispose();
      await foreignOwner.dispose();
    },
  );

  test(
    'recovery-ready exposes opaque proof and finish retires the journal',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        final claimed = await owner.claimOwned(intent);
        fixture.currentSession = _candidateSnapshot();
        await fixture.storage.completeRecoveryIntent(
          claimed,
          userId: 'candidate',
          serializedSession: fixture.currentSession!,
          isCurrent: () => owner.isActive(intent),
        );
        fixture.user = 'candidate';
        fixture.partitionUser = 'candidate';
        return OwnedAuthCallbackDisposition.recoveryReady;
      });
      final intent = await fixture.ready(
        owner,
        AuthCallbackKind.passwordRecovery,
      );
      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=recovery'),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      expect(owner.recoveryState, OwnedAuthRecoveryState.ready);
      expect(owner.recoveryAuthority, same(intent));
      await owner.dispose();
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      final wrongPartitionFixture = _Harness(secrets: fixture.secrets)
        ..user = 'candidate'
        ..currentSession = fixture.currentSession;
      final wrongPartition = wrongPartitionFixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      await wrongPartition.recover();
      expect(wrongPartition.recoveryState, OwnedAuthRecoveryState.none);
      expect(wrongPartition.recoveryAuthority, isNull);
      await wrongPartition.dispose();
      final restartedFixture = _Harness(secrets: fixture.secrets)
        ..user = 'candidate'
        ..partitionUser = 'candidate'
        ..currentSession = fixture.currentSession;
      final restarted = restartedFixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      await restarted.recover();
      expect(restarted.recoveryState, OwnedAuthRecoveryState.ready);
      final recovered = restarted.recoveryAuthority;
      expect(recovered, isNotNull);
      if (recovered == null) fail('Expected opaque recovery authority');
      await restarted.finish(recovered);
      expect(restarted.recoveryState, OwnedAuthRecoveryState.none);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      await restarted.dispose();
    },
  );

  test(
    'cold Google and interrupted preparing recovery cannot dispatch',
    () async {
      for (final kind in AuthCallbackKind.values) {
        final fixture = _Harness();
        final originating = fixture.coordinator(
          (intent, code) async => OwnedAuthCallbackDisposition.unavailable,
        );
        if (kind == AuthCallbackKind.google) {
          await fixture.ready(
            originating,
            kind,
            handler: (intent, code) async =>
                OwnedAuthCallbackDisposition.unavailable,
          );
        } else {
          await originating.prepare(
            kind,
            expectedUserId: 'origin',
            expiresAt: fixture.now.add(const Duration(hours: 1)),
          );
        }
        await originating.dispose();
        final coldFixture = _Harness(secrets: fixture.secrets);
        var effects = 0;
        final cold = coldFixture.coordinator((intent, code) async {
          effects++;
          return OwnedAuthCallbackDisposition.completed;
        });
        await cold.recover();
        expect(
          await cold.observe(
            fixture.callbackUri('unboundchat://auth-callback?code=canary'),
          ),
          OwnedAuthCallbackDisposition.ignored,
        );
        expect(effects, 0);
        expect(await coldFixture.storage.readCallbackIntent(), isNull);
        await cold.dispose();
      }
    },
  );

  test(
    'an unclaimed SDK-style success cannot authorize callback completion',
    () async {
      final fixture = _Harness();
      var handlerCalls = 0;
      final owner = fixture.coordinator((intent, code) async {
        handlerCalls++;
        return OwnedAuthCallbackDisposition.completed;
      });
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=canary'),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );
      expect(handlerCalls, 1);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.ready,
      );
      await owner.dispose();
    },
  );

  test(
    'unknown claimed exchange stays quarantined and cold initialization preserves canonical origin',
    () async {
      final fixture = _Harness();
      await fixture.storage.persistSession('fixture-origin-session');
      var effects = 0;
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        await owner.claimOwned(intent);
        effects++;
        await fixture.storage.persistSession('fixture-unknown-candidate');
        throw StateError('fixture-effect-outcome-unknown');
      });
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=canary'),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      await owner.dispose();
      final coldFixture = _Harness(secrets: fixture.secrets);
      final cold = coldFixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      await cold.recover();
      expect(await coldFixture.storage.accessToken(), 'fixture-origin-session');
      expect(await coldFixture.storage.readCallbackIntent(), isNull);
      expect(
        await cold.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=canary'),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
      expect(effects, 1);
      await cold.dispose();
    },
  );

  test(
    'abandoned early preparation clears its one RAM callback without effects',
    () async {
      final fixture = _Harness();
      var effects = 0;
      final owner = fixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      final intent = await owner.prepare(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: 'origin',
        expiresAt: fixture.now.add(const Duration(hours: 1)),
      );
      final early = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=canary'),
      );
      await owner.abandon(intent);
      expect(await early, OwnedAuthCallbackDisposition.cancelled);
      expect(effects, 0);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        () => owner.markPreparationSettled(intent),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await owner.dispose();
    },
  );

  test(
    'abandon joins held arm write before retiring and cannot resurrect ready debt',
    () async {
      final fixture = _Harness();
      var effects = 0;
      final owner = fixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      final intent = await owner.prepare(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: 'origin',
        expiresAt: fixture.now.add(const Duration(hours: 1)),
      );
      await fixture.storage.setItem(
        key: SecureAuthCallbackIntentStorage.verifierStorageKey,
        value: 'fixture-verifier/passwordRecovery',
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      fixture.secrets.readyWriteEntered = entered;
      fixture.secrets.readyWriteRelease = release;
      final arming = owner.arm(intent);
      final armingRefused = expectLater(
        arming,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await entered.future;
      var abandoned = false;
      final abandonment = owner.abandon(intent).then((_) => abandoned = true);
      await _turn();
      expect(abandoned, isFalse);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.preparing,
      );
      release.complete();
      await armingRefused;
      await abandonment;
      expect(abandoned, isTrue);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(effects, 0);
      final coldFixture = _Harness(secrets: fixture.secrets);
      final cold = coldFixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      await cold.recover();
      expect(
        await cold.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=canary'),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
      expect(effects, 0);
      await cold.dispose();
      await owner.dispose();
    },
  );

  test(
    'expired unclaimed recovery publishes categorical outcome and permits a new preparation',
    () async {
      final fixture = _Harness();
      var effects = 0;
      final owner = fixture.coordinator((intent, code) async {
        effects++;
        return OwnedAuthCallbackDisposition.completed;
      });
      final outcomes = <OwnedAuthCallbackOutcome>[];
      final subscription = owner.outcomeStream.listen(outcomes.add);
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      expect(
        await owner.observe(Uri.parse('https://foreign?code=canary')),
        OwnedAuthCallbackDisposition.ignored,
      );
      await _turn();
      expect(outcomes, isEmpty);
      fixture.now = fixture.now.add(const Duration(hours: 2));
      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=canary'),
        ),
        OwnedAuthCallbackDisposition.expired,
      );
      final next = await owner.prepare(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: fixture.user,
        expiresAt: fixture.now.add(const Duration(hours: 1)),
      );
      await _turn();
      expect(outcomes.map((e) => e.disposition), [
        OwnedAuthCallbackDisposition.expired,
      ]);
      expect(effects, 0);
      await owner.abandon(next);
      await owner.dispose();
      await subscription.cancel();
    },
  );

  test(
    'proved cancellation after held claimed handler may retire journal after actual join',
    () async {
      final fixture = _Harness();
      final entered = Completer<void>();
      final release = Completer<void>();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        await owner.claimOwned(intent);
        entered.complete();
        await release.future;
        // Trusted service boundary attests known rollback after actual effect join.
        return OwnedAuthCallbackDisposition.cancelled;
      });
      final intent = await fixture.ready(
        owner,
        AuthCallbackKind.passwordRecovery,
      );
      final callback = owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=fixture-held'),
      );
      await entered.future;
      var withdrawn = false;
      final withdrawal = owner.abandon(intent).then((_) => withdrawn = true);
      await _turn();
      expect(withdrawn, isFalse);
      expect(owner.isActive(intent), isFalse);
      release.complete();
      expect(await callback, OwnedAuthCallbackDisposition.cancelled);
      await withdrawal;
      expect(withdrawn, isTrue);
      expect(owner.isActive(intent), isFalse);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      await owner.dispose();
    },
  );

  test(
    'exact recovery dismissal cannot withdraw a replacement request',
    () async {
      final fixture = _Harness();
      final owner = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      final oldDismissal = owner.captureRecoveryDismissal();
      if (oldDismissal == null) fail('Expected exact non-authorizing target');
      expect(await owner.dismissRecovery(oldDismissal), isTrue);
      final replacement = await fixture.ready(
        owner,
        AuthCallbackKind.passwordRecovery,
      );
      expect(await owner.dismissRecovery(oldDismissal), isFalse);
      expect(owner.isOwned(replacement), isTrue);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.ready,
      );
      await owner.abandon(replacement);
      await owner.dispose();
    },
  );

  test(
    'unknown recovery claim is kept while its notice is dismissed',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        await owner.claimOwned(intent);
        return OwnedAuthCallbackDisposition.unavailable;
      });
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      expect(
        await owner.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-unknown',
          ),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );
      final dismissal = owner.captureRecoveryDismissal();
      if (dismissal == null) fail('Expected exact non-authorizing target');
      expect(owner.recoveryState, OwnedAuthRecoveryState.unavailable);
      expect(await owner.dismissRecovery(dismissal), isTrue);
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(owner.hasPendingRecovery, isTrue);
      expect(await owner.cancelPendingRecovery(), isFalse);
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      // Expiry of the quarantined claim must not raise the closed notice again.
      fixture.now = fixture.now.add(const Duration(hours: 2));
      await expectLater(
        fixture.ready(owner, AuthCallbackKind.passwordRecovery),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      await owner.dispose();
    },
  );

  test(
    'real auth-event invalidation fences new forms before actual ready retirement joins',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        final claimed = await owner.claimOwned(intent);
        fixture.user = 'candidate';
        fixture.partitionUser = 'candidate';
        fixture.currentSession = _candidateSnapshot();
        await fixture.storage.completeRecoveryIntent(
          claimed,
          userId: 'candidate',
          serializedSession: fixture.currentSession!,
          isCurrent: () => owner.isActive(intent),
        );
        return OwnedAuthCallbackDisposition.recoveryReady;
      });
      await fixture.ready(owner, AuthCallbackKind.passwordRecovery);
      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=fixture-event'),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      final retirement = owner.invalidateRecoveryAuthority();
      expect(owner.recoveryAuthority, isNull);
      expect(owner.recoveryState, OwnedAuthRecoveryState.unavailable);
      await retirement;
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      await owner.dispose();
    },
  );

  test(
    'cold held ready read cannot publish after an auth event without a RAM owner',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks warm;
      warm = fixture.coordinator(
        (intent, code) => _proveRecovery(fixture, warm, intent),
      );
      await _makeRecoveryReady(fixture, warm);
      await warm.dispose();
      final entered = Completer<void>();
      final release = Completer<void>();
      fixture.secrets.beforeRead = (key) async {
        if (key != SecureAuthCallbackIntentStorage.intentStorageKey) return;
        fixture.secrets.beforeRead = null;
        entered.complete();
        await release.future;
      };
      final cold = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      final recovery = cold.recover();
      await entered.future;
      final retirement = cold.invalidateRecoveryAuthority();
      expect(cold.recoveryAuthority, isNull);
      release.complete();
      await recovery;
      await retirement;
      expect(cold.recoveryAuthority, isNull);
      expect(cold.recoveryState, OwnedAuthRecoveryState.none);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      await cold.recover();
      expect(cold.recoveryAuthority, isNull);
      await cold.dispose();
    },
  );

  test(
    'cold and live recovery need the exact proved SDK digest even for the same user',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks warm;
      warm = fixture.coordinator(
        (intent, code) => _proveRecovery(fixture, warm, intent),
      );
      await _makeRecoveryReady(fixture, warm);
      final original = fixture.currentSession;
      fixture.currentSession = _candidateSnapshot(refresh: 'fixture-rotated');
      expect(warm.recoveryAuthority, isNull);
      expect(warm.recoveryState, OwnedAuthRecoveryState.unavailable);
      await warm.dispose();
      final cold = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      await cold.recover();
      expect(cold.recoveryAuthority, isNull);
      expect(fixture.user, 'candidate');
      expect(fixture.partitionUser, 'candidate');
      fixture.currentSession = original;
      await cold.invalidateRecoveryAuthority();
      await cold.recover();
      expect(cold.recoveryAuthority, isNull);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      await cold.dispose();
    },
  );

  test(
    'claimed SDK signed-in event preserves the actual new recovery proof',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator((intent, code) async {
        final claimed = await owner.claimOwned(intent);
        await owner.invalidateRecoveryAuthority();
        expect(owner.isActive(intent), isTrue);
        expect(
          (await fixture.storage.readCallbackIntent())?.phase,
          AuthCallbackPhase.claimed,
        );
        fixture.user = 'candidate';
        fixture.partitionUser = 'candidate';
        fixture.currentSession = _candidateSnapshot();
        await fixture.storage.completeRecoveryIntent(
          claimed,
          userId: 'candidate',
          serializedSession: fixture.currentSession!,
          isCurrent: () => owner.isActive(intent),
        );
        return OwnedAuthCallbackDisposition.recoveryReady;
      });
      await _makeRecoveryReady(fixture, owner);
      expect(owner.recoveryState, OwnedAuthRecoveryState.ready);
      expect(owner.recoveryAuthority, isNotNull);
      await owner.dispose();
    },
  );

  test(
    'repeated auth events and disposal join held PUT and retain exactly one unavailable debt',
    () async {
      final fixture = _Harness();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator(
        (intent, code) => _proveRecovery(fixture, owner, intent),
      );
      await _makeRecoveryReady(fixture, owner);
      final intent = owner.recoveryAuthority;
      if (intent == null) fail('Expected proved form');
      final entered = Completer<void>();
      final release = Completer<void>();
      final outcomes = <OwnedAuthCallbackOutcome>[];
      final subscription = owner.outcomeStream.listen(outcomes.add);
      final update = owner.withRecoveryPasswordUpdate<void>(
        intent,
        isCurrent: () => owner.isActive(intent),
        update: (claimed) async {
          expect(claimed.phase, AuthCallbackPhase.claimed);
          entered.complete();
          await release.future;
          if (!owner.isActive(intent)) {
            throw const AuthCallbackStorageUnavailable();
          }
        },
      );
      final refused = expectLater(
        update,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await entered.future;
      var retired = false;
      final retirement = Future.wait([
        owner.invalidateRecoveryAuthority(),
        owner.invalidateRecoveryAuthority(),
      ]).then((_) => retired = true);
      var disposed = false;
      final disposal = owner.dispose().then((_) => disposed = true);
      await _turn();
      expect(retired, isFalse);
      expect(disposed, isFalse);
      expect(owner.recoveryAuthority, isNull);
      release.complete();
      await refused;
      await retirement;
      await disposal;
      expect(
        outcomes.where(
          (event) =>
              event.disposition == OwnedAuthCallbackDisposition.unavailable,
        ),
        hasLength(1),
      );
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      await subscription.cancel();
    },
  );

  test(
    'failed pre-RAM durable retirement retains categorical debt and prevents preparation',
    () async {
      final failureLogs = captureServiceFailureLogs();

      final fixture = _Harness();
      late OwnedAuthCallbacks warm;
      warm = fixture.coordinator(
        (intent, code) => _proveRecovery(fixture, warm, intent),
      );
      await _makeRecoveryReady(fixture, warm);
      await warm.dispose();
      final cold = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      fixture.secrets.beforeDelete = (key) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
          throw StateError('fixture-durable-retirement-failure');
        }
      };
      await expectLater(
        cold.invalidateRecoveryAuthority(),
        throwsA(isA<StateError>()),
      );
      expect(cold.recoveryAuthority, isNull);
      expect(cold.recoveryState, OwnedAuthRecoveryState.none);
      await expectLater(
        cold.recover(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await expectLater(
        cold.prepare(
          AuthCallbackKind.passwordRecovery,
          expectedUserId: fixture.user,
          expiresAt: fixture.now.add(const Duration(hours: 1)),
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await cold.dispose();

      await Future<void>.delayed(Duration.zero);
      expectServiceFailureLog(
        failureLogs,
        event: 'sync.auth_observation.degraded',
        source: 'owned_auth_callbacks',
      );
      expect(
        failureLogs,
        contains(
          allOf(
            contains('event=sync.auth_observation.degraded'),
            contains('name=retry_recovery_retirement'),
          ),
        ),
      );
    },
  );

  test(
    'failed event retirement without a form shows nothing and retries on request',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final fixture = _Harness();
      final owner = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      addTearDown(owner.dispose);
      final states = <OwnedAuthRecoveryState>[];
      final subscription = owner.recoveryStateStream.listen(states.add);
      fixture.secrets.beforeRead = (key) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
          throw StateError('fixture-event-retirement-read-failure');
        }
      };
      await expectLater(
        owner.invalidateRecoveryAuthority(),
        throwsA(isA<StateError>()),
      );
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      expect(owner.captureRecoveryDismissal(), isNull);
      fixture.secrets.beforeRead = null;
      expect(await owner.cancelPendingRecovery(), isTrue);
      expect(owner.recoveryState, OwnedAuthRecoveryState.none);
      await _turn();
      expect(states, isEmpty);
      await subscription.cancel();
      expectServiceFailureLog(
        failureLogs,
        event: 'sync.auth_observation.degraded',
        source: 'owned_auth_callbacks',
      );
    },
  );

  test(
    'a later successful event retirement settles an earlier failure',
    () async {
      final fixture = _Harness();
      final owner = fixture.coordinator(
        (intent, code) async => OwnedAuthCallbackDisposition.refused,
      );
      addTearDown(owner.dispose);
      Future<void> failReads(String key) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
          throw StateError('fixture-event-retirement-read-failure');
        }
      }

      fixture.secrets.beforeRead = failReads;
      await expectLater(
        owner.invalidateRecoveryAuthority(),
        throwsA(isA<StateError>()),
      );
      fixture.secrets.beforeRead = null;
      await owner.invalidateRecoveryAuthority();
      // Settled debt needs no retry, so failing reads cannot refuse the request.
      fixture.secrets.beforeRead = failReads;
      expect(await owner.cancelPendingRecovery(), isTrue);
    },
  );

  test(
    'an older successful event retirement cannot settle a newer failure',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final fixture = _Harness();
      late OwnedAuthCallbacks owner;
      owner = fixture.coordinator(
        (intent, code) => _proveRecovery(fixture, owner, intent),
      );
      addTearDown(owner.dispose);
      await _makeRecoveryReady(fixture, owner);
      final intent = owner.recoveryAuthority;
      if (intent == null) fail('Expected proved form');
      final entered = Completer<void>();
      final release = Completer<void>();
      final update = owner.withRecoveryPasswordUpdate<void>(
        intent,
        isCurrent: () => owner.isActive(intent),
        update: (claimed) async {
          entered.complete();
          await release.future;
          if (!owner.isActive(intent)) {
            throw const AuthCallbackStorageUnavailable();
          }
        },
      );
      final refused = expectLater(
        update,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await entered.future;
      // The older event's read succeeds, then it joins the held update; the
      // newer event's read fails, so its failure lands before that success.
      var reads = 0;
      fixture.secrets.beforeRead = (key) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey &&
            ++reads > 1) {
          throw StateError('fixture-newer-retirement-failure');
        }
      };
      final older = owner.invalidateRecoveryAuthority();
      await expectLater(
        owner.invalidateRecoveryAuthority(),
        throwsA(isA<StateError>()),
      );
      release.complete();
      await refused;
      await older;
      expect(
        failureLogs.where(
          (line) => line.contains('name=retry_recovery_retirement'),
        ),
        isEmpty,
      );
      await expectLater(
        owner.cancelPendingRecovery(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(
        failureLogs,
        contains(
          allOf(
            contains('event=sync.auth_observation.degraded'),
            contains('name=retry_recovery_retirement'),
          ),
        ),
      );
    },
  );

  test('rejected recovery code releases its claim for another claim', () async {
    final logs = captureServiceFailureLogs();
    final fixture = _Harness();
    final owner = fixture.coordinator(
      (intent, code) async => throw StateError('unexpected cold exchange'),
    );
    addTearDown(owner.dispose);
    AuthCallbackIntent? first;
    AuthCallbackIntent? released;
    AuthCallbackIntent? second;
    await fixture.ready(
      owner,
      AuthCallbackKind.passwordRecovery,
      handler: (intent, code) async {
        first = await owner.claimOwned(intent);
        await owner.releaseRejectedRecoveryClaim(intent, isCurrent: () => true);
        released = await fixture.storage.readCallbackIntent();
        second = await owner.claimOwned(intent);
        return OwnedAuthCallbackDisposition.refused;
      },
    );

    expect(
      await owner.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=PRIVATE_CODE'),
      ),
      OwnedAuthCallbackDisposition.refused,
    );

    expect(first?.phase, AuthCallbackPhase.claimed);
    expect(released?.phase, AuthCallbackPhase.ready);
    expect(released?.instance, first?.instance);
    expect(
      released?.expiresAt.millisecondsSinceEpoch,
      first?.expiresAt.millisecondsSinceEpoch,
    );
    expect(second?.phase, AuthCallbackPhase.claimed);
    expect(second?.instance, first?.instance);
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.ok'),
          contains('stage=callback_release'),
          contains('kind=password_recovery'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('PRIVATE_CODE')));
  });

  for (final kind in AuthCallbackKind.values) {
    final reason = kind == AuthCallbackKind.passwordRecovery
        ? 'the origin partition changed'
        : 'the claim is a Google sign-in';
    test('claim release is refused and logged when $reason', () async {
      final logs = captureServiceFailureLogs();
      final fixture = _Harness();
      final owner = fixture.coordinator(
        (intent, code) async => throw StateError('unexpected cold exchange'),
      );
      addTearDown(owner.dispose);
      Object? refusal;
      String? journal;
      await fixture.ready(
        owner,
        kind,
        handler: (intent, code) async {
          await owner.claimOwned(intent);
          journal = fixture
              .secrets
              .values[SecureAuthCallbackIntentStorage.intentStorageKey];
          if (kind == AuthCallbackKind.passwordRecovery) {
            fixture.user = 'other';
          }
          try {
            await owner.releaseRejectedRecoveryClaim(
              intent,
              isCurrent: () => true,
            );
          } on AuthCallbackStorageUnavailable catch (error) {
            refusal = error;
          }
          return OwnedAuthCallbackDisposition.unavailable;
        },
      );

      expect(
        await owner.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=PRIVATE_CODE'),
        ),
        OwnedAuthCallbackDisposition.unavailable,
      );

      expect(refusal, isA<AuthCallbackStorageUnavailable>());
      expect(
        fixture.secrets.values[SecureAuthCallbackIntentStorage
            .intentStorageKey],
        journal,
      );
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.blocked'),
            contains('stage=callback_release'),
            contains('reason=release_refused'),
            contains('errorCode=sync_auth_callback_rejected'),
            contains('errorRuntimeType='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_CODE')));
    });
  }
}
