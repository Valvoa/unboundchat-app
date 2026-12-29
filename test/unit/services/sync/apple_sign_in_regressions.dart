// SPDX-License-Identifier: MIT
part of 'sync_auth_service_test.dart';

final class _ApplePort implements AppleSignInPort {
  @override
  bool supported = true;
  String? token = 'PRIVATE_APPLE_TOKEN';
  Object? error;
  final nonces = <String>[];

  @override
  Future<String?> identityToken({required String nonce}) async {
    nonces.add(nonce);
    final failure = error;
    if (failure != null) throw failure;
    return token;
  }
}

final class _AppleExchangeAuth extends Mock implements GoTrueClient {
  _AppleExchangeAuth(this.delegate);
  final GoTrueClient delegate;
  bool missingSession = false;
  Object? error;
  String? nonce;
  String? token;
  OAuthProvider? provider;

  @override
  User? get currentUser => delegate.currentUser;
  @override
  Session? get currentSession => delegate.currentSession;
  @override
  Stream<AuthState> get onAuthStateChange => delegate.onAuthStateChange;

  @override
  Future<AuthResponse> signInWithIdToken({
    required OAuthProvider provider,
    required String idToken,
    String? accessToken,
    String? nonce,
    String? captchaToken,
  }) async {
    this.provider = provider;
    token = idToken;
    this.nonce = nonce;
    final failure = error;
    if (failure != null) throw failure;
    if (missingSession) return AuthResponse();
    return delegate.signInWithPassword(password: 'synthetic');
  }
}

void _appleSignInTests() {
  group('Apple sign-in platform boundary', () {
    late List<String> logs;
    setUp(() {
      logs = [];
      AppLogger.instance.installSessionSink(logs.add);
    });
    tearDown(() => AppLogger.instance.clearSessionSink());

    void expectOutcome(String event, String errorCode) {
      final line = logs.singleWhere(
        (line) =>
            line.contains('event=$event ') &&
            line.contains('errorCode=$errorCode'),
      );
      expect(line, contains('flow=apple'));
      expect(line, contains('failureType='));
      expect(line, contains('elapsedMs='));
      expect(logs.join('\n'), isNot(contains('PRIVATE_')));
      expect(
        logs.any((line) => line.contains('event=sync.authentication.started')),
        isTrue,
      );
    }

    test('FOSS refuses Apple before departure or SDK work', () async {
      var departures = 0;
      final sut = _buildAuthSut(
        appleSignInPort: foss.platformAppleSignIn,
        prepareAuthDeparture: (_) async {
          departures++;
        },
      );
      addTearDown(sut.service.dispose);
      final result = await sut.service.signInWithApple();
      expect(result.success, isFalse);
      expect(departures, 0);
      expect(foss.platformAppleSignIn.supported, isFalse);
      expectOutcome(
        'sync.authentication.blocked',
        AppErrorCode.syncAppleUnavailable,
      );
      await expectLater(
        foss.platformAppleSignIn.identityToken(nonce: 'test'),
        throwsUnsupportedError,
      );
    });

    test(
      'missing identity token keeps existing error and logs its cause',
      () async {
        final port = _ApplePort()..token = null;
        final sut = _buildAuthSut(appleSignInPort: port);
        addTearDown(sut.service.dispose);
        final result = await sut.service.signInWithApple();
        expect(result.error, 'Apple sign in failed - missing identity token');
        expect(sut.service.currentState, SyncAuthState.error);
        expectOutcome(
          'sync.authentication.failed',
          AppErrorCode.syncAppleMissingToken,
        );
      },
    );

    for (final code in AppleAuthErrorCode.values) {
      test(
        'authorization ${code.name} preserves result and logs safely',
        () async {
          final port = _ApplePort()
            ..error = AppleAuthException(
              code: code,
              message: 'PRIVATE_PROVIDER_MESSAGE',
            );
          final sut = _buildAuthSut(appleSignInPort: port);
          addTearDown(sut.service.dispose);
          final result = await sut.service.signInWithApple();
          final cancelled = code == AppleAuthErrorCode.canceled;
          expect(result.error == 'Sign in cancelled', cancelled);
          final providerCode = switch (code) {
            AppleAuthErrorCode.canceled => 'canceled',
            AppleAuthErrorCode.failed => 'failed',
            AppleAuthErrorCode.invalidResponse => 'invalid_response',
            AppleAuthErrorCode.notHandled => 'not_handled',
            AppleAuthErrorCode.notInteractive => 'not_interactive',
            AppleAuthErrorCode.unknown => 'unknown',
            AppleAuthErrorCode.credentialExport => 'credential_export',
            AppleAuthErrorCode.credentialImport => 'credential_import',
            AppleAuthErrorCode.matchedExcludedCredential =>
              'matched_excluded_credential',
          };
          expect(logs.join('\n'), contains('providerCode=$providerCode'));
          expect(
            sut.service.currentState,
            cancelled ? SyncAuthState.unauthenticated : SyncAuthState.error,
          );
          if (!cancelled) {
            expect(
              result.error,
              'Apple sign in failed: PRIVATE_PROVIDER_MESSAGE',
            );
          }
          expectOutcome(
            cancelled
                ? 'sync.authentication.cancelled'
                : 'sync.authentication.failed',
            cancelled
                ? AppErrorCode.syncAppleCancelled
                : AppErrorCode.syncAppleAuthorizationFailed,
          );
        },
      );
    }

    for (final timeout in [false, true]) {
      test(
        'native ${timeout ? 'timeout' : 'error'} has a safe distinct log',
        () async {
          final error = timeout
              ? TimeoutException('PRIVATE_TIMEOUT')
              : StateError('PRIVATE_NATIVE_ERROR');
          final sut = _buildAuthSut(
            appleSignInPort: _ApplePort()..error = error,
          );
          addTearDown(sut.service.dispose);
          final result = await sut.service.signInWithApple();
          expect(result.error, 'Apple sign in failed: $error');
          expectOutcome(
            timeout
                ? 'sync.authentication.timed_out'
                : 'sync.authentication.failed',
            timeout
                ? AppErrorCode.syncAppleTimedOut
                : AppErrorCode.syncAppleFailed,
          );
        },
      );
    }

    for (final missingSession in [false, true]) {
      test('Apple exchange: missingSession=$missingSession', () async {
        final port = _ApplePort();
        late _AppleExchangeAuth auth;
        final sut = _buildAuthSut(
          appleSignInPort: port,
          wrapAuthClient: (delegate) =>
              auth = _AppleExchangeAuth(delegate)
                ..missingSession = missingSession,
        );
        addTearDown(sut.service.dispose);
        final result = await sut.service.signInWithApple();
        expect(auth.provider, OAuthProvider.apple);
        expect(auth.token, port.token);
        expect(auth.nonce, hasLength(32));
        expect(
          port.nonces.single,
          sha256.convert(utf8.encode(auth.nonce!)).toString(),
        );
        if (missingSession) {
          expect(
            result.error,
            'Apple sign in failed - Supabase did not return a session',
          );
          expect(sut.service.currentState, SyncAuthState.unauthenticated);
          expectOutcome(
            'sync.authentication.failed',
            AppErrorCode.syncAppleMissingSession,
          );
        } else {
          expect(result.success, isTrue, reason: result.error);
          expect(sut.service.currentState, SyncAuthState.authenticated);
          expect(
            logs.any(
              (line) => line.contains(
                'event=sync.authentication.ok flow=apple elapsedMs=',
              ),
            ),
            isTrue,
          );
          expect(logs.join('\n'), isNot(contains(port.token!)));
          expect(logs.join('\n'), isNot(contains(auth.nonce!)));
        }
      });
    }

    test('local account refusal logs the failed adoption', () async {
      final sut = _buildAuthSut(
        appleSignInPort: _ApplePort(),
        switchLocalDataIdentity: (userId) async => false,
        wrapAuthClient: (delegate) => _AppleExchangeAuth(delegate),
      );
      addTearDown(sut.service.dispose);
      expect((await sut.service.signInWithApple()).success, isFalse);
      expectOutcome('sync.authentication.failed', AppErrorCode.syncAppleFailed);
    });

    test('departure failure logs and never calls the native port', () async {
      final port = _ApplePort();
      final sut = _buildAuthSut(
        appleSignInPort: port,
        prepareAuthDeparture: (_) async =>
            throw StateError('PRIVATE_DEPARTURE'),
      );
      addTearDown(sut.service.dispose);
      expect((await sut.service.signInWithApple()).success, isFalse);
      expect(port.nonces, isEmpty);
      expectOutcome('sync.authentication.failed', AppErrorCode.syncAppleFailed);
    });

    for (final retired in [false, true]) {
      test('account replacement refused: retired=$retired', () async {
        final coordinator = AuthDepartureCoordinator();
        final port = _ApplePort();
        final sut = _buildAuthSut(
          appleSignInPort: port,
          accountReplacementCoordinator: coordinator,
        );
        if (retired) {
          await sut.service.dispose();
        } else {
          addTearDown(sut.service.dispose);
          final lease = coordinator.tryBeginAccountReplacement()!;
          addTearDown(lease.release);
        }
        final result = await sut.service.signInWithApple();
        expect(result.success, isFalse);
        expect(port.nonces, isEmpty);
        expectOutcome(
          'sync.authentication.blocked',
          AppErrorCode.syncAppleUnavailable,
        );
      });
    }

    test('backend failure is logged without its message', () async {
      final sut = _buildAuthSut(
        appleSignInPort: _ApplePort(),
        wrapAuthClient: (delegate) =>
            _AppleExchangeAuth(delegate)
              ..error = const AuthException('PRIVATE_BACKEND_FAILURE'),
      );
      addTearDown(sut.service.dispose);
      expect((await sut.service.signInWithApple()).success, isFalse);
      expectOutcome('sync.authentication.failed', AppErrorCode.syncAppleFailed);
    });
  });
}
