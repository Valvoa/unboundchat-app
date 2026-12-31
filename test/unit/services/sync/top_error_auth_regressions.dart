// SPDX-License-Identifier: MIT
part of 'sync_auth_service_test.dart';

final class _FailureAuth extends _ScriptedSignUpGoTrueClient {
  _FailureAuth(super.delegate, this.events);
  final StreamController<AuthState> events;
  Object? passwordError;
  int idTokenExchanges = 0;
  final oauthStarted = Completer<void>();

  @override
  Future<OAuthResponse> getOAuthSignInUrl({
    required OAuthProvider provider,
    String? redirectTo,
    String? scopes,
    Map<String, String>? queryParams,
  }) async {
    oauthStarted.complete();
    return OAuthResponse(provider: provider, url: 'https://example.test/oauth');
  }

  @override
  Future<AuthResponse> signInWithIdToken({
    required OAuthProvider provider,
    required String idToken,
    String? accessToken,
    String? nonce,
    String? captchaToken,
  }) {
    idTokenExchanges++;
    return delegate.signInWithPassword(password: 'synthetic');
  }

  @override
  Stream<AuthState> get onAuthStateChange => events.stream;
  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) async {
    final error = passwordError;
    if (error != null) throw error;
    return super.signInWithPassword(
      email: email,
      phone: phone,
      password: password,
      captchaToken: captchaToken,
    );
  }
}

void _topErrorAuthRegressions() {
  group('field failure diagnostics', () {
    late List<String> logs;
    setUp(() {
      logs = [];
      AppLogger.instance.installSessionSink(logs.add);
    });
    tearDown(() => AppLogger.instance.clearSessionSink());

    for (final malformed in [false, true]) {
      test(
        'salt read excludes raw ${malformed ? 'salt' : 'server text'} from logs',
        () async {
          final sut = _buildAuthSut();
          addTearDown(sut.service.dispose);
          const sentinel = 'PRIVATE_SALT!';
          if (malformed) {
            await sut.client.writeProfile({
              'id': 'user-auth',
              'encryption_salt': sentinel,
              'is_deleted': false,
              'reset_generation': 0,
            });
          } else {
            sut.adapter.beforeSelect = (_) async =>
                throw const PostgrestException(
                  message: sentinel,
                  code: '42501',
                );
          }
          await expectLater(
            sut.service.getStoredSalt(),
            throwsA(isA<Exception>()),
          );
          expect(
            logs.join('\n'),
            contains('event=sync.encryption_identity.failed'),
          );
          expect(logs.join('\n'), isNot(contains(sentinel)));
          expect(
            logs.join('\n'),
            contains(
              malformed
                  ? 'errorCode=sync_cloud_response_invalid'
                  : 'errorCode=sync_cloud_permission_denied',
            ),
          );
          if (!malformed) {
            expect(logs.join('\n'), contains('providerCode=42501'));
          }
        },
      );
    }

    test('salt read preserves a typed failure code', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      const failure = SyncReasonException(SyncStatusReason.serverWriteDenied);
      sut.adapter.beforeSelect = (_) async => throw failure;
      await expectLater(sut.service.getStoredSalt(), throwsA(same(failure)));
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.encryption_identity.failed'),
            contains('stage=salt_read'),
            contains('errorCode=server_write_denied'),
          ),
        ),
      );
    });

    test('salt read bootstrap refusal keeps its honest code', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      sut.adapter.ciphertextMigrationStatus = 'wait';
      await expectLater(
        sut.service.getStoredSalt(),
        throwsA(
          isA<LoggableError>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.syncCloudBootstrapRefused,
          ),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.encryption_identity.failed'),
            contains('stage=salt_read'),
            contains('errorCode=sync_cloud_bootstrap_refused'),
          ),
        ),
      );
      expect(logs.join('\n'), isNot(contains('errorCode=unknown_sync')));
    });

    test('profile adoption preserves a local keyring failure', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      await _installActiveSyncProfile(sut);
      when(() => sut.storage.read(any())).thenThrow(
        PlatformException(code: 'KeyringLocked', message: 'PRIVATE_KEYRING'),
      );
      final result = await sut.service.signInWithEmail(
        email: 'fixture@fixture.invalid',
        password: 'synthetic',
      );
      expect(result.success, isFalse);
      expect(result.errorCode, 'sync_auth_keyring_locked');
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.failed'),
            contains('errorCode=sync_auth_keyring_locked'),
            contains('reason=keyring_locked'),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('PRIVATE_KEYRING')));
    });

    test(
      'retryable desktop observation waits for the callback deadline',
      () async {
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final originalLauncher = UrlLauncherPlatform.instance;
        UrlLauncherPlatform.instance = _SuccessfulUrlLauncherPlatform();
        addTearDown(() => UrlLauncherPlatform.instance = originalLauncher);
        late _FailureAuth auth;
        final sut = _buildAuthSut(
          useDesktopGoogleSignIn: true,
          desktopOAuthTimeout: const Duration(milliseconds: 100),
          wrapAuthClient: (delegate) => auth = _FailureAuth(delegate, events),
        );
        addTearDown(sut.service.dispose);
        final pending = sut.service.signInWithGoogle();
        await auth.oauthStarted.future;
        events.addError(AuthRetryableFetchException());
        final result = await pending;
        expect(result.errorCode, AppErrorCode.syncAuthCallbackTimedOut);
        expect(logs.join('\n'), contains('reason=auth_service_unavailable'));
        expect(logs.join('\n'), isNot(contains('sync.authentication.failed')));
      },
    );

    test(
      'retryable auth stream error retains the established local session',
      () async {
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final sut = _buildAuthSut(
          wrapAuthClient: (delegate) => _FailureAuth(delegate, events),
        );
        addTearDown(sut.service.dispose);
        events.addError(
          AuthRetryableFetchException(message: 'PRIVATE_PROVIDER_TEXT'),
        );
        await Future<void>.delayed(Duration.zero);
        expect(sut.service.currentState, SyncAuthState.authenticated);
        final output = logs.join('\n');
        expect(output, contains('sync.authentication.degraded'));
        expect(output, contains('reason=auth_service_unavailable'));
        expect(output, contains('errorCode=sync_auth_service_unavailable'));
        expect(output, isNot(contains('PRIVATE_PROVIDER_TEXT')));
      },
    );

    test(
      'credential rejection is blocked and carries its reason to the result',
      () async {
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final sut = _buildAuthSut(
          wrapAuthClient: (delegate) => _FailureAuth(delegate, events)
            ..passwordError = const AuthException(
              'PRIVATE_PASSWORD',
              code: 'invalid_credentials',
            ),
        );
        addTearDown(sut.service.dispose);
        final result = await sut.service.signInWithEmail(
          email: 'private@example.test',
          password: 'PRIVATE_PASSWORD',
        );
        expect(result.errorCode, 'sync_auth_invalid_credentials');
        final output = logs.join('\n');
        expect(output, contains('sync.authentication.blocked'));
        expect(output, contains('reason=invalid_credentials'));
        expect(output, isNot(contains('PRIVATE_PASSWORD')));
      },
    );

    test(
      'retryable auth observation does not retire an active native prompt',
      () async {
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final port = FakeGoogleSignInPort();
        addTearDown(port.events.close);
        final reply = Completer<GoogleAccount>();
        port.authenticateReply = reply.future;
        late _FailureAuth auth;
        final sut = _buildAuthSut(
          googleSignInPort: port,
          useDesktopGoogleSignIn: false,
          wrapAuthClient: (delegate) => auth = _FailureAuth(delegate, events),
        );
        addTearDown(sut.service.dispose);
        final pending = sut.service.signInWithGoogle();
        while (!port.calls.contains('authenticate')) {
          await Future<void>.delayed(Duration.zero);
        }
        events.addError(AuthRetryableFetchException());
        await Future<void>.delayed(Duration.zero);
        reply.complete(port.account);
        expect((await pending).success, isTrue);
        expect(auth.idTokenExchanges, 1);
        expect(logs.join('\n'), contains('reason=auth_service_unavailable'));
      },
    );

    test(
      'retryable auth observation does not invalidate an in-flight cloud read',
      () async {
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final sut = _buildAuthSut(
          wrapAuthClient: (delegate) => _FailureAuth(delegate, events),
        );
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final entered = Completer<void>();
        final release = Completer<void>();
        sut.adapter.beforeRpc = (_) async {
          entered.complete();
          await release.future;
        };
        final pending = sut.service.getCloudAccountState();
        await entered.future;
        events.addError(AuthRetryableFetchException());
        await Future<void>.delayed(Duration.zero);
        release.complete();
        expect(await pending, SyncCloudAccountState.current);
        expect(logs.join('\n'), contains('reason=auth_service_unavailable'));
        expect(logs.join('\n'), contains('sync.cloud_account.started'));
        expect(logs.join('\n'), contains('sync.cloud_account.ok'));
        expect(logs.join('\n'), contains('elapsedMs='));
      },
    );

    test(
      'Google prompt cancellation returns cancelled and logs its reason',
      () async {
        final port = FakeGoogleSignInPort();
        addTearDown(port.events.close);
        // Create the rejection only once the service is listening.
        final reply = Completer<GoogleAccount>();
        port.authenticateReply = reply.future;
        final sut = _buildAuthSut(
          googleSignInPort: port,
          useDesktopGoogleSignIn: false,
        );
        addTearDown(sut.service.dispose);
        final pending = sut.service.signInWithGoogle();
        while (!port.calls.contains('authenticate')) {
          await Future<void>.delayed(Duration.zero);
        }
        reply.completeError(
          const GoogleAuthException(code: GoogleAuthErrorCode.canceled),
        );
        final result = await pending;
        expect(result.errorCode, AppErrorCode.syncAuthCancelled);
        expect(logs.join('\n'), contains('sync.authentication.cancelled'));
        expect(logs.join('\n'), contains('reason=user_cancelled'));
        expect(logs.join('\n'), isNot(contains('sync.authentication.failed')));
      },
    );

    test('Google missing token preserves a specific failure code', () async {
      final port = FakeGoogleSignInPort();
      addTearDown(port.events.close);
      port.account = FakeGoogleAccount(port, idToken: null);
      final sut = _buildAuthSut(
        googleSignInPort: port,
        useDesktopGoogleSignIn: false,
      );
      addTearDown(sut.service.dispose);
      final result = await sut.service.signInWithGoogle();
      expect(result.errorCode, 'sync_google_missing_token');
      expect(logs.join('\n'), contains('reason=missing_token'));
      expect(logs.join('\n'), contains('errorCode=sync_google_missing_token'));
    });

    for (final failure in [
      (
        error: const AuthException(
          'PRIVATE_RESET_DETAIL',
          code: 'validation_failed',
        ),
        code: 'sync_auth_provider_rejected',
      ),
      (
        error: StateError('PRIVATE_RESET_DETAIL'),
        code: 'sync_auth_state_invalid',
      ),
    ]) {
      test('password reset failure retains ${failure.code}', () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        when(
          () => sut.adapter.auth.resetPasswordForEmail(
            'fixture@fixture.invalid',
            redirectTo: 'https://unboundchat.net/auth-callback/',
          ),
        ).thenThrow(failure.error);
        expect(
          await sut.service.sendPasswordResetEmail('fixture@fixture.invalid'),
          isFalse,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.password_reset.failed'),
              contains('stage=send_request'),
              contains('errorCode=${failure.code}'),
              contains('failureType='),
            ),
          ),
        );
        expect(logs.join('\n'), isNot(contains('PRIVATE_RESET_DETAIL')));
        expect(logs.join('\n'), isNot(contains('fixture@fixture.invalid')));
      });
    }

    test(
      'cloud partition transition is blocked with a stable reason',
      () async {
        final sut = _buildAuthSut(
          partitionStatus: () => LocalDataPartitionStatus.switching,
        );
        addTearDown(sut.service.dispose);
        await expectLater(
          sut.service.getCloudAccountState(),
          throwsA(isA<SyncReasonException>()),
        );
        final output = logs.join('\n');
        expect(output, contains('sync.cloud_account.blocked'));
        expect(output, contains('reason=partition_not_ready'));
        expect(output, contains('errorCode=sync_partition_not_ready'));
        expect(output, isNot(contains('sync.cloud_account.failed')));
        expect(sut.service.currentUser, isNotNull);
      },
    );

    group('bootstrap admission', () {
      const current = 'bootstrap_sync_ciphertext_session_v4';
      const legacy = 'bootstrap_sync_ciphertext_session_v3';
      const canary = 'admissioncanary';
      const unexpected = 'private_salt_${canary}_private_token_session_id';
      Iterable<String> receipts() => logs.where(
        (line) =>
            line.contains('event=sync.auth_session.') &&
            line.contains('operation=bootstrap_ciphertext_session'),
      );

      for (final code in [
        'ok',
        'no_uid',
        'invalid_session',
        'stale_generation',
        'capability_missing',
        'lease_busy',
        'lease_future',
        'expired_unsupported',
        unexpected,
      ]) {
        final reason = code == unexpected ? 'unknown' : code;
        test('$reason logs once for concurrent callers', () async {
          final sut = _buildAuthSut();
          addTearDown(sut.service.dispose);
          final calls = <String>[];
          final release = Completer<void>();
          sut.adapter.bootstrapCode = code;
          sut.adapter.beforeRpc = (name) async {
            calls.add(name);
            await release.future;
          };
          final first = sut.service.bootstrapCiphertextSession();
          final second = sut.service.bootstrapCiphertextSession();
          release.complete();
          expect(await first, code == 'ok');
          expect(await second, code == 'ok');
          if (code != 'ok') {
            expect(await sut.service.bootstrapCiphertextSession(), isFalse);
            expect(logs.join(), contains('reason=bootstrap_retry_backoff'));
          }
          expect(calls, [current]);
          expect(receipts(), hasLength(1));
          expect(receipts().single, contains('reason=$reason'));
          for (final value in [
            'user-auth',
            'user_auth',
            'private_salt',
            canary,
            'private_token',
            'session_id',
            'generation=',
            'salt=',
            'userId=',
            'sessionId=',
            'token=',
          ]) {
            expect(logs.join(), isNot(contains(value)));
          }
          _expectRefreshTokensAbsent(logs);
        });
      }

      for (final admitted in [true, false]) {
        test('missing function uses legacy answer $admitted', () async {
          final sut = _buildAuthSut();
          addTearDown(sut.service.dispose);
          final calls = <String>[];
          sut.adapter.ciphertextMigrationStatus = admitted ? 'ready' : 'wait';
          sut.adapter.beforeRpc = (name) {
            calls.add(name);
            if (name == current) {
              throw const PostgrestException(
                code: 'PGRST202',
                message: unexpected,
              );
            }
          };
          expect(await sut.service.bootstrapCiphertextSession(), admitted);
          expect(calls, [current, legacy]);
          expect(
            receipts().single,
            contains(admitted ? 'reason=legacy_ok' : 'reason=legacy_refused'),
          );
          expect(logs.join(), contains('stage=bootstrap_v3_fallback'));
          expect(logs.join(), isNot(contains(unexpected)));
        });
      }

      group('server session', () {
        late _AuthSut sut;
        late Session session;
        late List<String> calls;

        Session issued(
          int issue, {
          String user = 'user-auth',
          String id = 'session-alpha',
        }) {
          String part(Object value) => base64Url
              .encode(utf8.encode(jsonEncode(value)))
              .replaceAll('=', '');
          return Session(
            accessToken: [
              part({'alg': 'HS256', 'typ': 'JWT'}),
              part({'sub': user, 'session_id': id, 'iat': issue}),
              part('fixture-signature'),
            ].join('.'),
            tokenType: 'bearer',
            user: User(
              id: user,
              appMetadata: const {},
              userMetadata: const {},
              aud: 'authenticated',
              createdAt: '',
            ),
          );
        }

        setUp(() {
          session = issued(1);
          calls = [];
          sut = _buildAuthSut(
            wrapAuthClient: (delegate) {
              final auth = _MockGoTrueClient();
              when(() => auth.currentUser).thenAnswer((_) => session.user);
              when(() => auth.currentSession).thenAnswer((_) => session);
              when(
                () => auth.onAuthStateChange,
              ).thenAnswer((_) => delegate.onAuthStateChange);
              return auth;
            },
          );
          addTearDown(sut.service.dispose);
        });

        test(
          'refresh during v4 still allows the missing-function fallback',
          () async {
            sut.adapter.beforeRpc = (name) {
              calls.add(name);
              if (name == current) {
                session = issued(2);
                throw const PostgrestException(
                  code: 'PGRST202',
                  message: unexpected,
                );
              }
            };
            expect(await sut.service.bootstrapCiphertextSession(), isTrue);
            expect(calls, [current, legacy]);
            expect(receipts().single, contains('reason=legacy_ok'));
            expect(logs.join(), isNot(contains('session-alpha')));
            expect(logs.join(), isNot(contains(session.accessToken)));
          },
        );

        test(
          'refresh keeps v3 until a new sign-in or account change',
          () async {
            sut.adapter.beforeRpc = (name) {
              calls.add(name);
              if (name == current) {
                throw const PostgrestException(
                  code: 'PGRST202',
                  message: unexpected,
                );
              }
            };
            expect(await sut.service.bootstrapCiphertextSession(), isTrue);
            session = issued(2);
            expect(await sut.service.bootstrapCiphertextSession(), isTrue);
            expect(calls, [current, legacy, legacy]);
            session = issued(3, id: 'session-beta');
            expect(await sut.service.bootstrapCiphertextSession(), isTrue);
            session = issued(4, user: 'other-user', id: 'session-beta');
            expect(await sut.service.bootstrapCiphertextSession(), isTrue);
            expect(calls, [
              current,
              legacy,
              legacy,
              current,
              legacy,
              current,
              legacy,
            ]);
            expect(receipts(), hasLength(4));
            expect(logs.join(), isNot(contains(unexpected)));
          },
        );

        test('refresh shares a pending refusal and its backoff', () async {
          final started = Completer<void>();
          final release = Completer<void>();
          sut.adapter.bootstrapCode = 'lease_busy';
          sut.adapter.beforeRpc = (name) async {
            calls.add(name);
            if (!started.isCompleted) started.complete();
            await release.future;
          };
          final first = sut.service.bootstrapCiphertextSession();
          await started.future;
          session = issued(2);
          final second = sut.service.bootstrapCiphertextSession();
          release.complete();
          expect(await first, isFalse);
          expect(await second, isFalse);
          expect(await sut.service.bootstrapCiphertextSession(), isFalse);
          expect(calls, [current]);
          expect(receipts().single, contains('reason=lease_busy'));
          expect(logs.join(), contains('reason=bootstrap_retry_backoff'));
        });

        test(
          'a replacement session does not inherit bootstrap refusal backoff',
          () async {
            sut.adapter.ciphertextMigrationStatus = 'wait';
            expect(await sut.service.bootstrapCiphertextSession(), isFalse);
            session = session.copyWith(accessToken: 'replacement-token');
            sut.adapter.ciphertextMigrationStatus = 'ready';
            expect(await sut.service.bootstrapCiphertextSession(), isTrue);
            expect(logs.join(), contains('stage=bootstrap_session_identity'));
            expect(logs.join(), isNot(contains('replacement-token')));
          },
        );

        test('a new sign-in while v4 is pending blocks fallback', () async {
          sut.adapter.beforeRpc = (name) {
            calls.add(name);
            if (calls.length == 1) {
              session = issued(2, id: 'session-beta');
              throw const PostgrestException(
                code: 'PGRST202',
                message: unexpected,
              );
            }
          };
          await expectLater(
            sut.service.bootstrapCiphertextSession(),
            throwsA(isA<SyncAuthContextChanged>()),
          );
          expect(receipts(), isEmpty);
          expect(
            logs.join(),
            contains('event=performance.bounded_operation.failed'),
          );
          expect(await sut.service.bootstrapCiphertextSession(), isTrue);
          expect(calls, [current, current]);
        });
      });

      test(
        'a gateway 404 fails without selecting v3 or starting backoff',
        () async {
          final sut = _buildAuthSut();
          addTearDown(sut.service.dispose);
          final calls = <String>[];
          const fault = PostgrestException(code: '404', message: unexpected);
          sut.adapter.beforeRpc = (name) {
            calls.add(name);
            if (calls.length == 1) throw fault;
          };
          await expectLater(
            sut.service.bootstrapCiphertextSession(),
            throwsA(same(fault)),
          );
          expect(receipts(), isEmpty);
          expect(
            logs.join(),
            contains('event=performance.bounded_operation.failed'),
          );
          expect(logs.join(), isNot(contains('bootstrap_v3_fallback')));
          expect(logs.join(), isNot(contains(unexpected)));
          expect(await sut.service.bootstrapCiphertextSession(), isTrue);
          expect(calls, [current, current]);
        },
      );

      test('a missing function cannot retry after session loss', () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        final calls = <String>[];
        sut.adapter.beforeRpc = (name) {
          calls.add(name);
          sut.client.expireSession();
          throw const PostgrestException(code: 'PGRST202', message: unexpected);
        };
        await expectLater(
          sut.service.bootstrapCiphertextSession(),
          throwsA(isA<SyncAuthContextChanged>()),
        );
        expect(calls, [current]);
        expect(receipts(), isEmpty);
        expect(
          logs.join(),
          contains('event=performance.bounded_operation.failed'),
        );
        expect(logs.join(), isNot(contains(unexpected)));
      });

      test('a late missing-function reply cannot start a fallback', () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(sut.service.dispose);
        final calls = <String>[];
        final release = Completer<void>();
        sut.adapter.beforeRpc = (name) async {
          calls.add(name);
          if (calls.length > 1) return;
          await release.future;
          throw const PostgrestException(code: 'PGRST202', message: unexpected);
        };
        await expectLater(
          sut.service.bootstrapCiphertextSession(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );
        release.complete();
        await pumpEventQueue();
        expect(receipts(), isEmpty);
        expect(logs.join(), contains('event=sync.push.timed_out'));
        expect(await sut.service.bootstrapCiphertextSession(), isTrue);
        expect(calls, [current, current]);
      });

      for (final fault in ['network', 'timeout', 'permission']) {
        test('$fault preserves failure without fallback or backoff', () async {
          final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
          addTearDown(sut.service.dispose);
          final calls = <String>[];
          final release = Completer<void>();
          addTearDown(release.complete);
          sut.adapter.bootstrapCode = 'ok';
          sut.adapter.beforeRpc = (name) async {
            calls.add(name);
            if (calls.length > 1) return;
            if (fault == 'network') throw const SocketException(unexpected);
            if (fault == 'timeout') return release.future;
            throw const PostgrestException(code: '42501', message: unexpected);
          };
          await expectLater(
            sut.service.bootstrapCiphertextSession(),
            throwsA(switch (fault) {
              'network' => isA<SyncReasonException>().having(
                (e) => e.reason,
                'reason',
                SyncStatusReason.networkErrorWillRetry,
              ),
              'timeout' => isA<BoundedRemoteTimeout>(),
              _ => isA<PostgrestException>(),
            }),
          );
          expect(receipts(), isEmpty);
          expect(logs.join(), isNot(contains('sync_cloud_bootstrap_refused')));
          expect(await sut.service.bootstrapCiphertextSession(), isTrue);
          expect(calls, [current, current]);
        });
      }
    });

    test(
      'bootstrap refusal shares a retry window across cloud readers',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        sut.adapter.ciphertextMigrationStatus = 'wait';
        var calls = 0;
        sut.adapter.beforeRpc = (name) async {
          if (name == 'bootstrap_sync_ciphertext_session_v4') calls++;
        };
        for (var attempt = 0; attempt < 4; attempt++) {
          await expectLater(
            sut.service.getCloudAccountState(),
            throwsA(
              isA<SyncReasonException>().having(
                (e) => e.reason,
                'reason',
                SyncStatusReason.accountValidityCheckFailed,
              ),
            ),
          );
        }
        expect(calls, 1);
        expect(
          logs.join('\n'),
          contains('errorCode=sync_cloud_bootstrap_refused'),
        );
      },
    );

    test(
      'bootstrap retries exponentially and clears backoff after success',
      () async {
        var now = DateTime.utc(2026, 11, 8);
        final sut = _buildAuthSut(bootstrapClock: () => now);
        addTearDown(sut.service.dispose);
        sut.adapter.ciphertextMigrationStatus = 'wait';
        var calls = 0;
        sut.adapter.beforeRpc = (name) async {
          if (name == 'bootstrap_sync_ciphertext_session_v4') calls++;
        };
        for (final seconds in [60, 120, 240, 480, 900, 900]) {
          expect(await sut.service.bootstrapCiphertextSession(), isFalse);
          final previous = calls;
          now = now.add(Duration(seconds: seconds - 1));
          expect(await sut.service.bootstrapCiphertextSession(), isFalse);
          expect(calls, previous);
          now = now.add(const Duration(seconds: 1));
        }
        sut.adapter.ciphertextMigrationStatus = 'ready';
        expect(await sut.service.bootstrapCiphertextSession(), isTrue);
        sut.adapter.ciphertextMigrationStatus = 'wait';
        expect(await sut.service.bootstrapCiphertextSession(), isFalse);
        final previous = calls;
        now = now.add(const Duration(seconds: 60));
        expect(await sut.service.bootstrapCiphertextSession(), isFalse);
        expect(calls, previous + 1);
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.auth_session.blocked'),
              contains('reason=bootstrap_retry_backoff'),
              contains('errorCode=sync_cloud_bootstrap_refused'),
            ),
          ),
        );
      },
    );

    test(
      'a pass inside the bootstrap retry window logs blocked, not failed',
      () async {
        final now = DateTime.utc(2026, 12, 14);
        final sut = _buildAuthSut(bootstrapClock: () => now);
        addTearDown(sut.service.dispose);
        sut.adapter.ciphertextMigrationStatus = 'wait';
        var calls = 0;
        Completer<void>? answer;
        sut.adapter.beforeRpc = (name) async {
          if (name != 'bootstrap_sync_ciphertext_session_v4') return;
          calls++;
          await answer?.future;
        };

        // One scheduler pass: the cloud account and salt readers run
        // together and share a single bootstrap admission.
        Future<List<String>> pass() async {
          final start = logs.length;
          answer = Completer<void>();
          final cloud = expectLater(
            sut.service.getCloudAccountState(),
            throwsA(
              isA<SyncReasonException>().having(
                (e) => e.reason,
                'reason',
                SyncStatusReason.accountValidityCheckFailed,
              ),
            ),
          );
          final container = ProviderContainer(
            overrides: [
              syncAuthProvider.overrideWithValue(sut.service),
              syncAuthStateProvider.overrideWithValue(
                const AsyncData(SyncAuthState.authenticated),
              ),
              syncAccessDecisionProvider.overrideWithValue(
                EntitlementDecision.unknown,
              ),
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
            ],
          );
          addTearDown(container.dispose);
          final salt = container.listen(hasSyncSaltProvider, (_, _) {});
          await pumpEventQueue();
          answer!.complete();
          await cloud;
          await pumpEventQueue();
          expect(
            salt.read().error,
            isA<LoggableError>().having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.syncCloudBootstrapRefused,
            ),
          );
          return logs.sublist(start);
        }

        Iterable<String> rows(List<String> lines, String event) =>
            lines.where((line) => line.contains('event=$event '));

        final first = await pass();
        expect(calls, 1);
        expect(rows(first, 'sync.cloud_account.failed'), [
          allOf(
            contains('reason=bootstrap_refused'),
            contains('errorCode=sync_cloud_bootstrap_refused'),
          ),
        ]);
        expect(rows(first, 'sync.encryption_identity.failed'), hasLength(2));

        final second = await pass();
        expect(calls, 1);
        for (final event in [
          'sync.cloud_account.failed',
          'sync.encryption_identity.failed',
        ]) {
          expect(rows(second, event), isEmpty, reason: event);
        }
        expect(rows(second, 'sync.cloud_account.blocked'), [
          allOf(
            contains('reason=bootstrap_retry_backoff'),
            contains('errorCode=sync_cloud_bootstrap_refused'),
          ),
        ]);
        expect(rows(second, 'sync.encryption_identity.blocked'), [
          allOf(
            contains('step=salt_check'),
            contains('errorCode=sync_cloud_bootstrap_refused'),
          ),
        ]);
      },
    );

    for (final operation in [
      'cloud_state',
      'reset_generation',
      'reauthentication_identity',
      'verifier',
    ]) {
      test(
        'bootstrap refusal fails $operation without claiming an upgrade',
        () async {
          final sut = _buildAuthSut();
          addTearDown(sut.service.dispose);
          sut.adapter.ciphertextMigrationStatus = 'wait';
          await expectLater(
            switch (operation) {
              'cloud_state' => sut.service.getCloudAccountState(),
              'reset_generation' => sut.service.ensureCurrentResetGeneration(),
              'reauthentication_identity' =>
                sut.service.readGenerationReauthenticationIdentity(),
              _ => sut.service.getVerifier(),
            },
            throwsA(
              isA<LoggableError>().having(
                (error) => error.errorCode,
                'errorCode',
                'sync_cloud_bootstrap_refused',
              ),
            ),
          );
          final output = logs.join('\n');
          if (operation == 'cloud_state' || operation == 'reset_generation') {
            expect(output, contains('sync.cloud_account.failed'));
            expect(output, contains('reason=bootstrap_refused'));
            expect(output, contains('errorCode=sync_cloud_bootstrap_refused'));
          }
          expect(output, isNot(contains('sync.cloud_account.blocked')));
          expect(output, isNot(contains('encryption_upgrade_in_progress')));
          expect(sut.service.currentUser, isNotNull);
        },
      );
    }

    test(
      'cloud profile refusal logs allowlisted provider reason without content',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        sut.adapter.beforeRpc = (_) => throw const PostgrestException(
          message: 'PRIVATE_SERVER_BODY',
          code: '42501',
        );
        await expectLater(
          sut.service.getCloudAccountState(),
          throwsA(isA<SyncReasonException>()),
        );
        final output = logs.join('\n');
        expect(output, contains('reason=permission_denied'));
        expect(output, contains('errorCode=sync_cloud_permission_denied'));
        expect(output, isNot(contains('PRIVATE_SERVER_BODY')));
      },
    );
  });
}
