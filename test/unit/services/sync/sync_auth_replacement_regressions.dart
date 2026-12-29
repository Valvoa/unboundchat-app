// SPDX-License-Identifier: MIT
part of 'sync_auth_service_test.dart';

final class _ReplacementAuth extends Mock implements GoTrueClient {
  _ReplacementAuth(this.delegate);

  final GoTrueClient delegate;
  Session? installed;
  int signOutCalls = 0;
  int googleExchangeCalls = 0;
  final states = StreamController<AuthState>.broadcast();

  @override
  User? get currentUser => currentSession?.user;
  @override
  Session? get currentSession => installed ?? delegate.currentSession;
  @override
  Stream<AuthState> get onAuthStateChange => states.stream;

  void install(String userId, String token) {
    installed = Session(
      accessToken: token,
      tokenType: 'bearer',
      user: User(
        id: userId,
        appMetadata: const {},
        userMetadata: null,
        aud: 'authenticated',
        createdAt: '',
      ),
    );
    states.add(AuthState(AuthChangeEvent.signedIn, installed));
  }

  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) => delegate.signInWithPassword(email: email, password: password);

  @override
  Future<AuthResponse> signInWithIdToken({
    required OAuthProvider provider,
    required String idToken,
    String? accessToken,
    String? nonce,
    String? captchaToken,
  }) {
    googleExchangeCalls++;
    return delegate.signInWithPassword(password: 'synthetic');
  }

  @override
  Future<OAuthResponse> getOAuthSignInUrl({
    required OAuthProvider provider,
    String? redirectTo,
    String? scopes,
    Map<String, String>? queryParams,
  }) async =>
      OAuthResponse(provider: provider, url: 'https://example.test/oauth');

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    signOutCalls++;
    await delegate.signOut(scope: scope);
    installed = null;
    states.add(const AuthState(AuthChangeEvent.signedOut, null));
  }
}

final class _HeldGooglePrompt extends Fake
    with MockPlatformInterfaceMixin
    implements GoogleSignInPlatform {
  @override
  Stream<AuthenticationEvent>? get authenticationEvents => null;
  final started = Completer<void>();
  final response = Completer<AuthenticationResults>();

  @override
  Future<void> init(InitParameters params) async {}
  @override
  bool supportsAuthenticate() => true;
  @override
  Future<AuthenticationResults> authenticate(AuthenticateParameters params) {
    started.complete();
    return response.future;
  }
}

final class _DesktopCallbackLauncher extends UrlLauncherPlatform {
  _DesktopCallbackLauncher({this.beforeAcknowledgement});
  final Future<void> Function()? beforeAcknowledgement;
  final launched = Completer<void>();
  @override
  Null get linkDelegate => null;
  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    await beforeAcknowledgement?.call();
    launched.complete();
    return true;
  }
}

Future<T> _collectDesktopAuthZoneErrors<T>(
  Future<T> Function() action,
  List<Object> errors,
) {
  final result = Completer<T>();
  runZonedGuarded(() async {
    try {
      result.complete(await action());
    } catch (error, stackTrace) {
      result.completeError(error, stackTrace);
    }
  }, (error, stackTrace) => errors.add(error));
  return result.future;
}

void _authReplacementRegressions() {
  group('replacement continuation authority', () {
    for (final change in ['A-B-A', 'token', 'disposed', 'closed']) {
      test(
        'anonymous setup read authority permanently refuses $change',
        () async {
          late _ReplacementAuth auth;
          final sut = _buildAuthSut(
            wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
          );
          addTearDown(sut.service.dispose);
          addTearDown(auth.states.close);
          final initial = auth.currentSession!;
          final owner = sut.service.captureAnonymousSetupAuthority();
          expect(owner.isCurrent, isTrue);
          owner.requireCurrent();
          if (change == 'disposed') {
            await sut.service.dispose();
          } else if (change == 'closed') {
            final closing = owner.close();
            expect(owner.close(), same(closing));
            await closing;
          } else {
            auth.install(
              change == 'token' ? initial.user.id : 'other-account',
              'synthetic-replacement-token',
            );
            if (change == 'A-B-A') {
              auth.install(initial.user.id, initial.accessToken);
            }
            await Future<void>.delayed(Duration.zero);
          }
          expect(owner.isCurrent, isFalse);
          expect(
            owner.requireCurrent,
            throwsA(isA<AuthAnonymousSetupContextChanged>()),
          );
          await owner.close();
          expect(auth.signOutCalls, 0);
          expect(auth.googleExchangeCalls, 0);
        },
      );
    }

    for (final change in ['newer', 'A-B-A', 'disposed']) {
      test('cloud wipe delayed evidence rejects $change session', () async {
        late _ReplacementAuth auth;
        final activations = <String?>[];
        final sut = _buildAuthSut(
          wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
          sharedStorage: {
            'sync_encryption_salt': 'private',
            'sync_enabled': 'true',
          },
          switchLocalDataIdentity: (id) async {
            activations.add(id);
            return true;
          },
        );
        addTearDown(sut.service.dispose);
        addTearDown(() => auth.states.close());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': 'DELETED',
          'is_deleted': true,
        });
        final initial = auth.currentSession!;
        final started = Completer<void>();
        final release = Completer<void>();
        sut.adapter.beforeSelect = (table) async {
          if (table != 'user_sync_profiles') return;
          started.complete();
          await release.future;
        };
        final probe = sut.service.ensureCurrentResetGeneration();
        await started.future;
        if (change == 'disposed') {
          await sut.service.dispose();
        } else {
          auth.install('new-account', 'new-token');
          if (change == 'A-B-A') {
            auth.install(initial.user.id, initial.accessToken);
          }
        }
        await Future<void>.delayed(Duration.zero);
        release.complete();
        expect(await probe, isFalse);
        expect(auth.signOutCalls, 0);
        expect(activations, isEmpty);
        expect(sut.storageBacking, {
          'sync_encryption_salt': 'private',
          'sync_enabled': 'true',
        });
      });
    }

    test('cloud wipe queued departure rejects newer session', () async {
      late _ReplacementAuth auth;
      final coordinator = AuthDepartureCoordinator();
      final blocking = coordinator.tryBeginAccountReplacement()!;
      final sut = _buildAuthSut(
        accountReplacementCoordinator: coordinator,
        wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
        sharedStorage: {'sync_encryption_salt': 'private'},
      );
      addTearDown(sut.service.dispose);
      addTearDown(() => auth.states.close());
      final wipe = sut.service.handleCloudAccountWiped();
      await Future<void>.delayed(Duration.zero);
      auth.install('new-account', 'new-token');
      await Future<void>.delayed(Duration.zero);
      blocking.release();
      await wipe;
      expect(auth.signOutCalls, 0);
      expect(sut.storageBacking, {'sync_encryption_salt': 'private'});
    });

    test('cloud wipe departure preparation rejects newer session', () async {
      late _ReplacementAuth auth;
      final entered = Completer<void>();
      final release = Completer<void>();
      final activations = <String?>[];
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
        sharedStorage: {'sync_encryption_salt': 'private'},
        prepareAuthDeparture: (_) async {
          entered.complete();
          await release.future;
        },
        switchLocalDataIdentity: (id) async {
          activations.add(id);
          return true;
        },
      );
      addTearDown(sut.service.dispose);
      addTearDown(() => auth.states.close());
      final wipe = sut.service.handleCloudAccountWiped();
      await entered.future;
      auth.install('new-account', 'new-token');
      await Future<void>.delayed(Duration.zero);
      release.complete();
      await wipe;
      expect(auth.signOutCalls, 0);
      expect(activations, isEmpty);
      expect(sut.storageBacking, {'sync_encryption_salt': 'private'});
    });

    for (final switching in [false, true]) {
      test(
        'generation inference ${switching ? 'switching probe is read-only' : 'ready owner persists'}',
        () async {
          final sut = _buildAuthSut(
            partitionStatus: () => switching
                ? LocalDataPartitionStatus.switching
                : LocalDataPartitionStatus.ready,
            sharedStorage: {'sync_encryption_salt': 'active-salt'},
          );
          addTearDown(sut.service.dispose);
          await _installActiveSyncProfile(sut);
          expect(
            await sut.service.ensureCurrentResetGeneration(
              allowSameIdentityTransition: switching,
            ),
            isTrue,
          );
          expect(sut.storageBacking, {
            'sync_encryption_salt': 'active-salt',
            if (!switching) 'sync_reset_generation': '0',
          });
        },
      );
    }

    for (final dispose in [false, true]) {
      for (final failed in [false, true]) {
        test(
          'native Google held initialization ${dispose ? 'disposal' : 'new session'} settles before late ${failed ? 'failure' : 'success'}',
          () async {
            final original = GoogleSignInPlatform.instance;
            final platform = _HeldGooglePrompt();
            GoogleSignInPlatform.instance = platform;
            addTearDown(() => GoogleSignInPlatform.instance = original);
            final initialized = Completer<void>();
            final release = Completer<void>();
            addTearDown(() {
              if (!release.isCompleted) release.complete();
            });
            final coordinator = AuthDepartureCoordinator();
            late _ReplacementAuth auth;
            final activations = <String?>[];
            var initializationCalls = 0;
            final initialization = GoogleSignInInitialization.forTesting(
              initialize: ({clientId, serverClientId}) async {
                initializationCalls++;
                await GoogleSignIn.instance.initialize(
                  clientId: clientId,
                  serverClientId: serverClientId,
                );
                initialized.complete();
                await release.future;
              },
            );
            final sut = _buildAuthSut(
              accountReplacementCoordinator: coordinator,
              useDesktopGoogleSignIn: false,
              googleSignInInitialization: initialization,
              wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
              sharedStorage: {'sync_encryption_salt': 'retained'},
              switchLocalDataIdentity: (id) async {
                activations.add(id);
                return true;
              },
            );
            addTearDown(sut.service.dispose);
            addTearDown(() => auth.states.close());
            final flow = sut.service.signInWithGoogle();
            await initialized.future;
            final departure = coordinator.beginAuthDeparture();
            if (dispose) {
              await sut.service.dispose();
            } else {
              auth.install('new-account', 'new-token');
            }
            // These must settle while initialization remains pending. A
            // post-initialization freshness check alone cannot satisfy this.
            expect(
              (await flow.timeout(const Duration(seconds: 1))).success,
              isFalse,
            );
            final departureLease = await departure.timeout(
              const Duration(seconds: 1),
            );
            departureLease.release();
            expect(release.isCompleted, isFalse);
            expect(platform.started.isCompleted, isFalse);
            expect(auth.googleExchangeCalls, 0);
            expect(auth.signOutCalls, 0);
            expect(activations, isEmpty);
            expect(sut.storageBacking, {'sync_encryption_salt': 'retained'});

            final rebuilt = _buildAuthSut(
              accountReplacementCoordinator: coordinator,
              googleSignInInitialization: initialization,
            );
            addTearDown(rebuilt.service.dispose);
            expect(
              (await rebuilt.service.signInWithEmail(
                email: 'synthetic@test.com',
                password: 'synthetic',
              )).success,
              isTrue,
            );
            if (failed) {
              release.completeError(
                StateError('synthetic initialization failure'),
              );
            } else {
              release.complete();
            }
            // The test harness also rejects any unhandled late SDK error.
            for (var i = 0; i < 4; i++) {
              await Future<void>.delayed(Duration.zero);
            }
            expect(initializationCalls, 1);
            expect(platform.started.isCompleted, isFalse);
            expect(auth.googleExchangeCalls, 0);
            expect(auth.signOutCalls, 0);
            expect(activations, isEmpty);
            expect(sut.storageBacking, {'sync_encryption_salt': 'retained'});
            if (!dispose) expect(auth.currentUser?.id, 'new-account');
          },
        );
      }
    }

    test(
      'desktop OAuth retains callback before launch acknowledgement',
      () async {
        final previousLauncher = UrlLauncherPlatform.instance;
        late _ReplacementAuth auth;
        final activations = <String?>[];
        final sut = _buildAuthSut(
          useDesktopGoogleSignIn: true,
          desktopOAuthTimeout: const Duration(milliseconds: 100),
          wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
          switchLocalDataIdentity: (id) async {
            activations.add(id);
            return true;
          },
        );
        UrlLauncherPlatform.instance = _DesktopCallbackLauncher(
          beforeAcknowledgement: () async {
            auth.install('user-auth', 'synthetic-early-desktop-session');
            await Future<void>.delayed(Duration.zero);
          },
        );
        addTearDown(() async {
          UrlLauncherPlatform.instance = previousLauncher;
          await sut.service.dispose();
          await auth.states.close();
        });
        final result = await sut.service.signInWithGoogle();
        expect(result.success, isTrue);
        expect(activations, ['user-auth']);
        expect(auth.googleExchangeCalls, 0);
      },
    );

    test(
      'desktop OAuth callback error settles without unhandled stream errors',
      () async {
        final previousLauncher = UrlLauncherPlatform.instance;
        final launcher = _DesktopCallbackLauncher();
        UrlLauncherPlatform.instance = launcher;
        final errors = <Object>[];
        final activations = <String?>[];
        final result = await _collectDesktopAuthZoneErrors(() async {
          late _ReplacementAuth auth;
          final sut = _buildAuthSut(
            useDesktopGoogleSignIn: true,
            desktopOAuthTimeout: const Duration(milliseconds: 100),
            wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
            switchLocalDataIdentity: (id) async {
              activations.add(id);
              return true;
            },
          );
          try {
            final flow = sut.service.signInWithGoogle();
            await launcher.launched.future;
            for (var i = 0; i < 10; i++) {
              await Future<void>.delayed(Duration.zero);
            }
            auth.states.addError(
              const AuthException(
                'synthetic-callback-description',
                code: 'access_denied',
              ),
            );
            return await flow;
          } finally {
            await sut.service.dispose();
            await auth.states.close();
            UrlLauncherPlatform.instance = previousLauncher;
          }
        }, errors);
        expect(result.success, isFalse);
        expect(result.error, isNot(contains('timed out')));
        expect(errors, isEmpty);
        expect(activations, isEmpty);
      },
    );

    test('desktop OAuth disposal settles before its callback timeout', () async {
      final previousLauncher = UrlLauncherPlatform.instance;
      final launcher = _DesktopCallbackLauncher();
      UrlLauncherPlatform.instance = launcher;
      late _ReplacementAuth auth;
      final coordinator = AuthDepartureCoordinator();
      final activations = <String?>[];
      final sut = _buildAuthSut(
        useDesktopGoogleSignIn: true,
        desktopOAuthTimeout: const Duration(milliseconds: 500),
        accountReplacementCoordinator: coordinator,
        wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
        switchLocalDataIdentity: (id) async {
          activations.add(id);
          return true;
        },
      );
      final flow = sut.service.signInWithGoogle();
      bool settled = false;
      // Observe actual flow completion, including failure, without forcing it.
      final observed = flow.then((result) {
        settled = true;
        return result;
      });
      try {
        await launcher.launched.future;
        for (var i = 0; i < 10; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        await sut.service.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(settled, isTrue);
        final lease = coordinator.tryBeginAccountReplacement();
        expect(lease, isNotNull);
        lease?.release();
        expect(activations, isEmpty);
      } finally {
        // The injected500ms budget also bounds natural-red cleanup.
        await observed;
        await sut.service.dispose();
        await auth.states.close();
        UrlLauncherPlatform.instance = previousLauncher;
      }
    });

    test('desktop callback keeps auth token through delayed profile', () async {
      final originalLauncher = UrlLauncherPlatform.instance;
      UrlLauncherPlatform.instance = _SuccessfulUrlLauncherPlatform();
      addTearDown(() => UrlLauncherPlatform.instance = originalLauncher);
      late _ReplacementAuth auth;
      final coordinator = AuthDepartureCoordinator();
      final started = Completer<void>();
      final release = Completer<void>();
      final sut = _buildAuthSut(
        accountReplacementCoordinator: coordinator,
        wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
      );
      addTearDown(sut.service.dispose);
      addTearDown(() => auth.states.close());
      sut.adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        started.complete();
        await release.future;
      };
      final flow = sut.service.signInWithGoogle();
      // Browser launch uses several asynchronous SDK/launcher steps before
      // the callback listener is attached; settle them without real time.
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(coordinator.tryBeginAccountReplacement(), isNull);
      auth.install('user-auth', 'desktop-session');
      await started.future;
      expect(coordinator.tryBeginAccountReplacement(), isNull);
      release.complete();
      expect((await flow).success, isTrue);
      coordinator.tryBeginAccountReplacement()!.release();
    });

    test('A-B-A auth event sequence does not restore old completion', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      late _ReplacementAuth auth;
      var switched = false;
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
        switchLocalDataIdentity: (_) async => switched = true,
      );
      addTearDown(sut.service.dispose);
      addTearDown(() => auth.states.close());
      sut.adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        started.complete();
        await release.future;
      };
      final flow = sut.service.signInWithEmail(
        email: 'first@test.com',
        password: 'synthetic',
      );
      await started.future;
      auth.install('other-user', 'other-session');
      auth.install('user-auth', 'fake-access-user-auth');
      await Future<void>.delayed(Duration.zero);
      release.complete();
      expect((await flow).success, isFalse);
      expect(switched, isFalse);
      expect(auth.signOutCalls, 0);
    });

    test('profile completion retains token and sign-out waits', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      sut.adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        started.complete();
        await release.future;
      };
      final replacement = sut.service.signInWithEmail(
        email: 'first@test.com',
        password: 'synthetic',
      );
      await started.future;
      expect(sut.service.currentState, SyncAuthState.loading);
      final overlap = await sut.service.signInWithEmail(
        email: 'second@test.com',
        password: 'synthetic',
      );
      var departed = false;
      final departure = sut.service.signOut().then((_) => departed = true);
      await Future<void>.delayed(Duration.zero);
      expect(overlap.success, isFalse);
      expect(departed, isFalse);
      release.complete();
      expect((await replacement).success, isTrue);
      await departure;
      expect(sut.service.currentUser, isNull);
    });

    for (final unavailable in [false, true]) {
      for (final returnsToOrigin in [false, true]) {
        test('late ${unavailable ? 'failed' : 'successful'} profile cannot '
            'change ${returnsToOrigin ? 'A-B-A' : 'newer'} session', () async {
          final started = Completer<void>();
          final release = Completer<void>();
          late _ReplacementAuth auth;
          final activations = <String?>[];
          final sut = _buildAuthSut(
            wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
            switchLocalDataIdentity: (id) async {
              activations.add(id);
              return true;
            },
          );
          addTearDown(sut.service.dispose);
          addTearDown(() => auth.states.close());
          sut.adapter.beforeSelect = (table) async {
            if (table != 'user_sync_profiles') return;
            started.complete();
            await release.future;
            if (unavailable) throw StateError('synthetic unavailable profile');
          };
          final first = sut.service.signInWithEmail(
            email: 'first@test.com',
            password: 'synthetic',
          );
          await started.future;
          final originalSession = auth.currentSession!;
          auth.install('new-account', 'new-session');
          await Future<void>.delayed(Duration.zero);
          if (returnsToOrigin) {
            auth.installed = originalSession;
            auth.states.add(
              AuthState(AuthChangeEvent.signedIn, originalSession),
            );
            await Future<void>.delayed(Duration.zero);
          }
          release.complete();
          expect((await first).success, isFalse);
          expect(
            auth.currentUser?.id,
            returnsToOrigin ? originalSession.user.id : 'new-account',
          );
          expect(auth.signOutCalls, 0);
          expect(activations, isEmpty);
          expect(sut.service.currentState, SyncAuthState.loading);
        });
      }
    }

    test('disposal before profile completion cancels partition work', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final activations = <String?>[];
      final sut = _buildAuthSut(
        switchLocalDataIdentity: (id) async {
          activations.add(id);
          return true;
        },
      );
      sut.adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        started.complete();
        await release.future;
      };
      final first = sut.service.signInWithEmail(
        email: 'first@test.com',
        password: 'synthetic',
      );
      await started.future;
      await sut.service.dispose();
      release.complete();
      expect((await first).success, isFalse);
      expect(activations, isEmpty);
    });

    test(
      'owned cutover survives facade disposal and still checks session',
      () async {
        late _AuthSut sut;
        final coordinator = AuthDepartureCoordinator();
        var checked = false;
        sut = _buildAuthSut(
          accountReplacementCoordinator: coordinator,
          activateLocalDataIdentityWithAuthority:
              (id, {required isCurrent}) async {
                expect(id, 'user-auth');
                expect(isCurrent(), isTrue);
                await sut.service.dispose();
                expect(isCurrent(), isTrue);
                expect(coordinator.tryBeginAccountReplacement(), isNull);
                checked = true;
                return true;
              },
        );
        final result = await sut.service.signInWithEmail(
          email: 'first@test.com',
          password: 'synthetic',
        );
        expect(result.success, isTrue);
        expect(checked, isTrue);
        coordinator.tryBeginAccountReplacement()!.release();
      },
    );

    test(
      'sign-out callback re-entry cancels its parent without deadlock',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        sut.adapter.beforeSelect = (table) async {
          if (table == 'user_sync_profiles') await sut.service.signOut();
        };
        final result = await sut.service
            .signInWithEmail(email: 'first@test.com', password: 'synthetic')
            .timeout(const Duration(seconds: 5));
        expect(result.success, isFalse);
        expect(sut.service.currentUser, isNull);
      },
    );

    test('revocation callback re-entry cannot wait on its own token', () async {
      final activations = <String?>[];
      final sut = _buildAuthSut(
        switchLocalDataIdentity: (id) async {
          activations.add(id);
          return true;
        },
      );
      addTearDown(sut.service.dispose);
      sut.adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        await sut.service.handleRevokedSession();
      };
      final result = await sut.service
          .signInWithEmail(email: 'first@test.com', password: 'synthetic')
          .timeout(const Duration(seconds: 5));
      expect(result.success, isFalse);
      expect(activations, [null]);
      expect(sut.service.currentUser, isNull);
    });

    for (final failed in [false, true]) {
      test(
        'native Google late ${failed ? 'failure' : 'success'} preserves newer session',
        () async {
          final original = GoogleSignInPlatform.instance;
          final platform = _HeldGooglePrompt();
          GoogleSignInPlatform.instance = platform;
          addTearDown(() => GoogleSignInPlatform.instance = original);
          final coordinator = AuthDepartureCoordinator();
          late _ReplacementAuth auth;
          final activations = <String?>[];
          final sut = _buildAuthSut(
            accountReplacementCoordinator: coordinator,
            useDesktopGoogleSignIn: false,
            googleSignInInitialization: GoogleSignInInitialization.forTesting(
              initialize: ({clientId, serverClientId}) =>
                  GoogleSignIn.instance.initialize(
                    clientId: clientId,
                    serverClientId: serverClientId,
                  ),
            ),
            wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
            switchLocalDataIdentity: (id) async {
              activations.add(id);
              return true;
            },
          );
          addTearDown(sut.service.dispose);
          addTearDown(() => auth.states.close());
          final flow = sut.service.signInWithGoogle();
          await platform.started.future;
          auth.install('new-account', 'new-session');
          await Future<void>.delayed(Duration.zero);
          if (failed) {
            platform.response.completeError(
              StateError('synthetic cancelled prompt'),
            );
          } else {
            platform.response.complete(
              const AuthenticationResults(
                user: GoogleSignInUserData(
                  email: 'test@example.test',
                  id: 'google-user',
                ),
                authenticationTokens: AuthenticationTokenData(
                  idToken: 'synthetic',
                ),
              ),
            );
          }
          expect((await flow).success, isFalse);
          expect(auth.currentUser?.id, 'new-account');
          expect(auth.signOutCalls, 0);
          expect(auth.googleExchangeCalls, 0);
          expect(activations, isEmpty);
          coordinator.tryBeginAccountReplacement()!.release();
        },
      );
    }

    for (final dispose in [false, true]) {
      test(
        'native Google prompt retains ownership ${dispose ? 'after disposal' : 'through completion'}',
        () async {
          final original = GoogleSignInPlatform.instance;
          final platform = _HeldGooglePrompt();
          GoogleSignInPlatform.instance = platform;
          addTearDown(() => GoogleSignInPlatform.instance = original);
          final coordinator = AuthDepartureCoordinator();
          late _ReplacementAuth auth;
          final sut = _buildAuthSut(
            accountReplacementCoordinator: coordinator,
            useDesktopGoogleSignIn: false,
            googleSignInInitialization: GoogleSignInInitialization.forTesting(
              initialize: ({clientId, serverClientId}) =>
                  GoogleSignIn.instance.initialize(
                    clientId: clientId,
                    serverClientId: serverClientId,
                  ),
            ),
            wrapAuthClient: (delegate) => auth = _ReplacementAuth(delegate),
          );
          addTearDown(sut.service.dispose);
          addTearDown(() => auth.states.close());
          final first = sut.service.signInWithGoogle();
          await platform.started.future;
          if (dispose) await sut.service.dispose();
          expect(coordinator.tryBeginAccountReplacement(), isNull);
          platform.response.complete(
            const AuthenticationResults(
              user: GoogleSignInUserData(
                email: 'test@example.test',
                id: 'google-user',
              ),
              authenticationTokens: AuthenticationTokenData(
                idToken: 'synthetic',
              ),
            ),
          );
          expect((await first).success, !dispose);
          coordinator.tryBeginAccountReplacement()!.release();
        },
      );
    }
  });
}
