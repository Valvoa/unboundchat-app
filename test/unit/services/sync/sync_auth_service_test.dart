// SPDX-License-Identifier: MIT
import '../../../helpers/deployment_fixtures.dart';
import 'package:unboundchat/services/debug_control/remote_cleanup_tracker.dart';

// sync_auth_service tests.
//
// Targets: lib/services/sync/sync_auth_service.dart.
//
// Strategy:
//   - Real SyncAuthService constructed with a FakeSupabaseAdapter for
//     the SupabaseClient surface and an in-memory MockSecureStorageService
//     for persistence.
//   - The MockSecureStorageService is backed by a Map so reads return
//     what was written (mocktail can't do that out of the box).

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart'
    show AsyncData, NotifierProvider, ProviderContainer;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:unbound_platform/unbound_platform.dart';
// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;
// ignore: depend_on_referenced_packages
import 'package:google_sign_in_platform_interface/google_sign_in_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_public_key.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/departed_account_erasure.dart'
    show checkSyncStorageDelete;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';
import 'package:unboundchat/services/hermes/hermes_push_registration_departure.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart'
    show registerSupabaseAuthTransport;
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/google_sign_in_initialization.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/remote_blob_store.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/attachment_sync_operation.dart';
import 'package:unboundchat/services/sync/sync_auth_failure.dart'
    show SyncAuthContextChanged;
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    show hasSyncSaltProvider, syncAuthProvider, syncAuthStateProvider;
import 'package:unboundchat/services/sync/sync_encryption_service.dart'
    show SyncEncryptionService, SyncEncryptionState;
import 'package:unboundchat/services/sync/sync_types.dart';
import 'package:unboundchat/services/sync/sync_remote_pager.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart'
    show EntitlementDecision, syncAccessDecisionProvider;
import 'package:unboundchat/shared/providers/connectivity_provider.dart'
    show NetworkStatus, networkStatusProvider;

import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_google_sign_in_port.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/service_failure_logs.dart';

part 'sync_auth_replacement_regressions.dart';
part 'apple_sign_in_regressions.dart';
part 'top_error_auth_regressions.dart';

final class _DeleteUserFunctionsClient extends Mock implements FunctionsClient {
  _DeleteUserFunctionsClient(this.events);

  final List<String>? events;
  int status = 200;
  Object? data = const <String, dynamic>{
    'success': true,
    'status': 'completed',
  };
  FunctionException? error;
  int invocationCount = 0;
  Object? lastBody;
  final List<Object?> bodies = [];
  final List<({int status, Object? data})> scriptedResponses = [];

  @override
  Future<FunctionResponse> invoke(
    String functionName, {
    Map<String, String>? headers,
    Object? body,
    Iterable<http.MultipartFile>? files,
    Map<String, dynamic>? queryParameters,
    HttpMethod method = HttpMethod.post,
    String? region,
  }) async {
    if (functionName != 'delete-user' || method != HttpMethod.post) {
      throw UnimplementedError('Unsupported fake Edge Function invocation');
    }
    events?.add('server-delete');
    invocationCount++;
    lastBody = body;
    bodies.add(body);
    final invocationError = error;
    if (invocationError != null) throw invocationError;
    final scripted = scriptedResponses.isEmpty
        ? null
        : scriptedResponses.removeAt(0);
    final responseStatus = scripted?.status ?? status;
    final responseData = scripted?.data ?? data;
    if (responseStatus < 200 || responseStatus >= 300) {
      throw FunctionException(status: responseStatus, details: responseData);
    }
    return FunctionResponse(status: responseStatus, data: responseData);
  }
}

final class _DeleteUserSupabaseAdapter extends FakeSupabaseAdapter {
  _DeleteUserSupabaseAdapter(
    super.client, {
    super.userEmail,
    List<String>? events,
  }) : deleteUserFunctions = _DeleteUserFunctionsClient(events);

  final _DeleteUserFunctionsClient deleteUserFunctions;
  GoTrueClient? authOverride;

  @override
  GoTrueClient get auth => authOverride ?? super.auth;

  @override
  FunctionsClient get functions => deleteUserFunctions;
}

final class _ObservedGoTrueClient extends Mock implements GoTrueClient {
  _ObservedGoTrueClient(
    this.delegate,
    this.events, {
    this.authStarted,
    this.authRelease,
  });

  final GoTrueClient delegate;
  final List<String> events;
  final Completer<void>? authStarted;
  final Future<void>? authRelease;

  @override
  User? get currentUser => delegate.currentUser;

  @override
  Session? get currentSession => delegate.currentSession;

  @override
  Stream<AuthState> get onAuthStateChange => delegate.onAuthStateChange;

  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) async {
    events.add('provider-auth');
    final started = authStarted;
    if (started != null && !started.isCompleted) started.complete();
    final release = authRelease;
    if (release != null) await release;
    return delegate.signInWithPassword(
      email: email,
      phone: phone,
      password: password,
      captchaToken: captchaToken,
    );
  }

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    events.add('provider-sign-out');
    await delegate.signOut(scope: scope);
  }

  @override
  Future<AuthResponse> refreshSession([String? refreshToken]) async {
    events.add('provider-refresh');
    final response = await delegate.refreshSession(refreshToken);
    (delegate.currentSession as dynamic).setExpiresAt(
      (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 3600,
    );
    return response;
  }
}

/// GoTrue stand-in that scripts the signup reply and counts every
/// password sign-in, so the "no second credential call" contract of
/// [SyncAuthService.signUpWithEmail] is observable.
final class _ScriptedSignUpGoTrueClient extends Mock implements GoTrueClient {
  _ScriptedSignUpGoTrueClient(this.delegate, {this.signUpResponse});

  final GoTrueClient delegate;

  /// When null the real fake's reply (session + user) is used.
  final AuthResponse? signUpResponse;

  int signInWithPasswordCalls = 0;

  @override
  User? get currentUser => delegate.currentUser;

  @override
  Session? get currentSession => delegate.currentSession;

  @override
  Stream<AuthState> get onAuthStateChange => delegate.onAuthStateChange;

  @override
  Future<AuthResponse> signUp({
    String? email,
    String? phone,
    required String password,
    String? emailRedirectTo,
    Map<String, dynamic>? data,
    String? captchaToken,
    OtpChannel channel = OtpChannel.sms,
  }) async {
    final scripted = signUpResponse;
    if (scripted != null) return scripted;
    return delegate.signUp(email: email, phone: phone, password: password);
  }

  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) async {
    signInWithPasswordCalls++;
    return delegate.signInWithPassword(
      email: email,
      phone: phone,
      password: password,
      captchaToken: captchaToken,
    );
  }

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) =>
      delegate.signOut(scope: scope);
}

/// User shape Supabase returns from signUp when confirmation is enabled:
/// a user row, no session. [identities] is empty for an address that is
/// already registered, non-empty for a genuinely new one.
final class _FakeUserIdentity extends Mock implements UserIdentity {}

final class _UnconfirmedUser extends Mock implements User {
  _UnconfirmedUser({required this.identitiesValue});

  final List<UserIdentity>? identitiesValue;

  @override
  String get id => 'user-unconfirmed';

  @override
  String? get email => 'newbie@test.com';

  @override
  List<UserIdentity>? get identities => identitiesValue;
}

final class _DesktopOAuthSupabaseAdapter extends FakeSupabaseAdapter {
  _DesktopOAuthSupabaseAdapter(super.client, this.authClient);

  final GoTrueClient authClient;

  @override
  GoTrueClient get auth => authClient;
}

final class _MockGoTrueClient extends Mock implements GoTrueClient {}

final class _MockGoTrueAdminApi extends Mock implements GoTrueAdminApi {}

final class _SuccessfulUrlLauncherPlatform extends UrlLauncherPlatform {
  @override
  Null get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async => true;
}

final class _RetryableBlobStore
    implements RemoteBlobStore, GenerationRemoteBlobStore {
  _RetryableBlobStore({this.failDeletes = false});

  final Map<String, Uint8List> objects = {};
  bool failDeletes;
  int pendingCleanup = 0;

  @override
  Future<int> getCleanupPendingCount() async => pendingCleanup;

  @override
  Future<RemoteBlobCleanupReceipt> forgetWorkspaceHistory(
    String syncId,
  ) async =>
      RemoteBlobCleanupReceipt(deletedCount: 0, pendingCount: pendingCleanup);

  @override
  Future<String> putGenerationObject(
    String logicalKey,
    Uint8List bytes, {
    required int resetGeneration,
    String contentType = 'application/octet-stream',
  }) async {
    await putObject(logicalKey, bytes, contentType: contentType);
    return logicalKey;
  }

  void Function()? beforeList;
  int deleteAttempts = 0;

  @override
  Future<bool> ensureAvailable() async => true;

  @override
  Future<void> putObject(
    String key,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
  }) async {
    objects[key] = Uint8List.fromList(bytes);
  }

  @override
  Future<Uint8List> getObject(String key, {int? expectedSize}) async =>
      Uint8List.fromList(objects[key]!);

  @override
  Future<List<String>> listObjectKeys({required String prefix}) async {
    beforeList?.call();
    return objects.keys.where((key) => key.startsWith(prefix)).toList();
  }

  @override
  Future<void> deleteObjects(List<String> keys) async {
    deleteAttempts++;
    if (failDeletes) throw StateError('injected blob cleanup failure');
    for (final key in keys) {
      objects.remove(key);
    }
  }
}

class _AuthSut {
  _AuthSut({
    required this.service,
    required this.server,
    required this.client,
    required this.adapter,
    required this.storage,
    required this.storageBacking,
  });

  final SyncAuthService service;
  final FakeSyncServer server;
  final FakeSyncServerClient client;
  final _DeleteUserSupabaseAdapter adapter;
  final MockSecureStorageService storage;
  final Map<String, String> storageBacking;
}

final class _TestAuthDepartureResumeHandle
    implements AuthDepartureResumeHandle {
  const _TestAuthDepartureResumeHandle(this._resume);

  final Future<void> Function() _resume;

  @override
  Future<void> resume() => _resume();
}

class _IntentStorage extends Mock implements FlutterSecureStorage {}

_AuthSut _buildAuthSut({
  String userId = 'user-auth',
  String email = 'user-auth@test.com',
  Map<String, String>? sharedStorage,
  LocalDataPartitionStatus Function()? partitionStatus,
  String? partitionUserId,
  LocalAccountDeletionCutover? deleteLocalAccountAndActivateGuest,
  Future<void> Function(LocalDataAccountErasureIntent)? onPersistDeletionIntent,
  Future<void> Function(LocalDataAccountErasureIntent)?
  clearLocalAccountErasureIntent,
  AccountDeletionRetryWait? waitForAccountDeletionRetry,
  void Function(LocalDataIdentity, RemoteAccountDeletionPending)?
  onAccountDeletionPending,
  List<String>? deletionEvents,
  int deleteUserStatus = 200,
  Object? deleteUserData,
  FakeSyncServer? syncServer,
  RemoteBlobStore? blobStore,
  RemoteBlobStore? legacyBlobStore,
  AppLogger? diagnosticLogger,
  Future<bool> Function(String? userId)? switchLocalDataIdentity,
  LocalDataIdentityActivation? activateLocalDataIdentityWithAuthority,
  bool? useDesktopGoogleSignIn,
  bool useLoopbackAuth = false,
  Duration desktopOAuthTimeout = const Duration(minutes: 5),
  GoogleSignInInitialization? googleSignInInitialization,
  GoogleSignInPort? googleSignInPort,
  AppleSignInPort? appleSignInPort,
  Future<void> Function(AuthDepartureLease?)? prepareAuthDeparture,
  Future<AuthDepartureResumeHandle?> Function()? prepareReversibleAuthDeparture,
  Future<void> Function()? resumeAuthDeparture,
  AuthDepartureCoordinator? accountReplacementCoordinator,
  List<String>? authBoundaryEvents,
  Completer<void>? authBoundaryStarted,
  Future<void>? authBoundaryRelease,
  SyncTimeouts timeouts = const SyncTimeouts(),
  DateTime Function()? bootstrapClock,
  GoTrueClient Function(GoTrueClient delegate)? wrapAuthClient,
  Future<bool> Function()? deviceSessionProbe,
  Future<void> Function()? deviceRegistration,
}) {
  final server = syncServer ?? FakeSyncServer.entitled();
  final client = server.newClient(userId: userId);
  final adapter = _DeleteUserSupabaseAdapter(
    client,
    userEmail: email,
    events: deletionEvents,
  );
  // Global departure now confirms remote revocation before SDK/local cleanup.
  final admin = _MockGoTrueAdminApi();
  when(() => adapter.auth.admin).thenReturn(admin);
  when(
    () => admin.signOut(any(), scope: SignOutScope.global),
  ).thenAnswer((_) async {});
  adapter.deleteUserFunctions.status = deleteUserStatus;
  if (deleteUserData != null) {
    adapter.deleteUserFunctions.data = deleteUserData;
  }
  if (authBoundaryEvents != null) {
    adapter.authOverride = _ObservedGoTrueClient(
      adapter.auth,
      authBoundaryEvents,
      authStarted: authBoundaryStarted,
      authRelease: authBoundaryRelease,
    );
  }
  if (wrapAuthClient != null) {
    adapter.authOverride = wrapAuthClient(adapter.auth);
  }

  final storage = MockSecureStorageService();
  // A mocked store is no account partition: sign-out departs Guest here and
  // erases no device keys.
  when(
    () => storage.localDataIdentity,
  ).thenReturn(const LocalDataIdentity.guest());
  // Use the shared map by reference so two instances can share state
  // (simulating an app restart with persistent SecureStorage).
  final backing = sharedStorage ?? <String, String>{};
  when(() => storage.read(any())).thenAnswer((inv) async {
    return backing[inv.positionalArguments[0] as String];
  });
  when(() => storage.write(any(), any())).thenAnswer((inv) async {
    backing[inv.positionalArguments[0] as String] =
        inv.positionalArguments[1] as String;
  });
  when(() => storage.delete(any())).thenAnswer((inv) async {
    deletionEvents?.add(
      'secure-delete:${inv.positionalArguments[0] as String}',
    );
    backing.remove(inv.positionalArguments[0] as String);
  });

  final intentStorage = _IntentStorage();
  String? savedIntent;
  LocalDataAccountErasureIntent? persisted;
  when(
    () => intentStorage.read(key: any(named: 'key')),
  ).thenAnswer((_) async => savedIntent);
  when(
    () => intentStorage.write(
      key: any(named: 'key'),
      value: any(named: 'value'),
    ),
  ).thenAnswer((invocation) async {
    final encoded = invocation.namedArguments[#value] as String;
    final fields = jsonDecode(encoded) as Map<String, dynamic>;
    final intent = LocalDataAccountErasureIntent(
      identity: LocalDataIdentity.authenticated(fields['user_id'] as String),
      capability: fields['capability'] as String,
    );
    final onPersist = onPersistDeletionIntent;
    if (onPersist == null) {
      deletionEvents?.add('persist-intent');
    } else {
      await onPersist(intent);
    }
    savedIntent = encoded;
    persisted = intent;
  });
  when(() => intentStorage.delete(key: any(named: 'key'))).thenAnswer((
    _,
  ) async {
    final clear = clearLocalAccountErasureIntent;
    if (clear == null) {
      deletionEvents?.add('clear-intent');
    } else {
      await clear(persisted!);
    }
    savedIntent = null;
    persisted = null;
  });

  final service = SyncAuthService(
    supabaseClient: adapter,
    bootstrapClock: bootstrapClock,
    deviceSessionProbe: deviceSessionProbe ?? () async => true,
    deviceRegistration: deviceRegistration ?? () async {},
    secureStorage: storage,
    ownershipGuard: partitionStatus == null && partitionUserId == null
        ? null
        : SyncIdentityGuard(
            identity: LocalDataIdentity.authenticated(
              partitionUserId ?? userId,
            ),
            currentSupabaseUserId: () => userId,
            partitionStatus: partitionStatus,
          ),
    deleteLocalAccountAndActivateGuest: deleteLocalAccountAndActivateGuest,
    accountErasureIntents:
        SecureStorageLocalDataAccountErasureIntentPersistence(
          storage: intentStorage,
          retryTransientFailures: false,
        ),
    accountDeletionCapabilityClient: adapter.deleteUserFunctions,
    waitForAccountDeletionRetry: waitForAccountDeletionRetry,
    onAccountDeletionPending: onAccountDeletionPending,
    blobStore: blobStore,
    legacyBlobStore: legacyBlobStore,
    diagnosticLogger: diagnosticLogger,
    switchLocalDataIdentity: switchLocalDataIdentity,
    activateLocalDataIdentityWithAuthority:
        activateLocalDataIdentityWithAuthority,
    useDesktopGoogleSignIn: useDesktopGoogleSignIn,
    useLoopbackAuth: useLoopbackAuth,
    desktopOAuthTimeout: desktopOAuthTimeout,
    googleSignInInitialization: googleSignInInitialization,
    googleSignInPort: googleSignInPort,
    appleSignInPort: appleSignInPort,
    prepareAuthDeparture: prepareAuthDeparture,
    prepareReversibleAuthDeparture:
        prepareReversibleAuthDeparture ??
        (prepareAuthDeparture == null && resumeAuthDeparture == null
            ? null
            : () async {
                await prepareAuthDeparture?.call(null);
                final resume = resumeAuthDeparture;
                return resume == null
                    ? null
                    : _TestAuthDepartureResumeHandle(resume);
              }),
    accountReplacementCoordinator: accountReplacementCoordinator,
    timeouts: timeouts,
  );
  return _AuthSut(
    service: service,
    server: server,
    client: client,
    adapter: adapter,
    storage: storage,
    storageBacking: backing,
  );
}

Future<void> _installActiveSyncProfile(_AuthSut sut) {
  return sut.client.writeProfile({
    'id': 'user-auth',
    'encryption_salt': 'active-salt',
    'is_deleted': false,
    'reset_generation': 0,
  });
}

Future<void> _advanceServerResetGeneration(_AuthSut sut) async {
  await _installActiveSyncProfile(sut);
  final wipe = await sut.service.wipeAllRemoteData();
  expect(wipe.success, isTrue, reason: wipe.error);
  final error = await sut.service.storeEncryptionIdentity(
    salt: Uint8List.fromList(List<int>.filled(32, 7)),
    verifierCiphertext: 'replacement-verifier',
    verifierNonce: 'replacement-nonce',
  );
  expect(error, isNull);
  expect(sut.client.resetGeneration, 1);
}

Future<void> _advanceServerResetGenerationAgain(_AuthSut sut) async {
  await _installActiveSyncProfile(sut);
  final wipe = await sut.service.wipeAllRemoteData();
  expect(wipe.success, isTrue, reason: wipe.error);
  final error = await sut.service.storeEncryptionIdentity(
    salt: Uint8List.fromList(List<int>.filled(32, 8)),
    verifierCiphertext: 'second-replacement-verifier',
    verifierNonce: 'second-replacement-nonce',
  );
  expect(error, isNull);
  expect(sut.client.resetGeneration, 2);
}

const _tinyAuthTimeouts = SyncTimeouts(
  read: Duration(milliseconds: 10),
  write: Duration(milliseconds: 10),
  cycle: Duration(milliseconds: 10),
);

Future<T> _neverCompletes<T>() => Completer<T>().future;

/// The departing account's six sync slots, with synthetic values.
const _departingSyncSlots = <String, String>{
  'sync_enabled': 'true',
  'sync_encryption_salt': 'fixture-salt',
  'sync_pending_encryption_identity': 'fixture-pending-identity',
  'sync_key_material_v2': 'fixture-key-material',
  'sync_derived_key': 'fixture-derived-key',
  'sync_key_salt': 'fixture-key-salt',
};

const _fixtureRefreshToken = 'fixture-refresh-user-auth';

/// GoTrue's stored form of an expired session of the fixture account.
String _expiredUserAuthSession() => _userAuthSession(secondsLeft: -60);

/// GoTrue's stored form of a session of the fixture account whose access
/// token expires [secondsLeft] seconds from now.
String _userAuthSession({required int secondsLeft}) {
  String encode(Map<String, Object> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + secondsLeft;
  return jsonEncode({
    'access_token':
        '${encode({'alg': 'HS256', 'typ': 'JWT'})}.'
        '${encode({'sub': 'user-auth', 'exp': exp})}.fixture-signature',
    'refresh_token': _fixtureRefreshToken,
    'token_type': 'bearer',
    'user': {
      'id': 'user-auth',
      'aud': 'authenticated',
      'role': 'authenticated',
      'email': 'user-auth@test.com',
      'created_at': '2026-10-02T00:00:00Z',
      'app_metadata': <String, Object>{},
      'user_metadata': <String, Object>{},
    },
  });
}

/// A GoTrue refresh answer as the server sends it.
http.Response _refreshAnswer(int status, Object? json, {bool typed = true}) =>
    http.Response(
      json == null ? '' : jsonEncode(json),
      status,
      headers: {
        'content-type': 'application/json',
        if (typed) 'x-supabase-api-version': '2024-01-01',
      },
    );

const _refreshNotFound = {
  'code': 'refresh_token_not_found',
  'msg': 'Invalid Refresh Token: Refresh Token Not Found',
};

typedef _RefreshEvidence = ({
  _AuthSut sut,
  GoTrueClient auth,
  List<String> logs,
  List<http.Request> requests,
  List<SignOutReason?> signOuts,
  List<Object> authErrors,
  String? Function() localOwner,
});

/// A real GoTrue client whose refreshes pass through the registered public-key
/// transport, owned by a sync auth fixture that holds the six slots.
/// [sessionSecondsLeft] places the initial session's expiry; by default it
/// expired a minute ago.
Future<_RefreshEvidence> _refreshEvidenceSut({
  required Future<http.Response> Function() answer,
  bool autoRefreshToken = false,
  bool initialSession = true,
  int sessionSecondsLeft = -60,
  String? partitionUserId,
  SyncTimeouts timeouts = const SyncTimeouts(),
}) async {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  final requests = <http.Request>[];
  final transport = SupabasePublicKeyClient(
    SupabasePublicKey('fixture-public-key'),
    MockClient((request) async {
      requests.add(request);
      if (request.url.path == '/auth/v1/token' &&
          request.url.queryParameters['grant_type'] == 'refresh_token') {
        return answer();
      }
      throw StateError('Unexpected fixture HTTP operation');
    }),
  );
  addTearDown(transport.close);
  final auth = GoTrueClient(
    url: 'https://fixture.invalid/auth/v1',
    httpClient: transport,
    autoRefreshToken: autoRefreshToken,
  );
  addTearDown(auth.dispose);
  if (initialSession) {
    await auth.setInitialSession(
      _userAuthSession(secondsLeft: sessionSecondsLeft),
    );
  }
  final signOuts = <SignOutReason?>[];
  final authErrors = <Object>[];
  final observed = auth.onAuthStateChange.listen((state) {
    if (state.event == AuthChangeEvent.signedOut) {
      signOuts.add(state.signOutReason);
    }
  }, onError: authErrors.add);
  addTearDown(observed.cancel);
  String? localOwner = 'user-auth';
  final sut = _buildAuthSut(
    sharedStorage: {..._departingSyncSlots},
    partitionUserId: partitionUserId,
    timeouts: timeouts,
    switchLocalDataIdentity: (userId) async {
      localOwner = userId;
      return true;
    },
    wrapAuthClient: (_) => auth,
  );
  addTearDown(sut.service.dispose);
  registerSupabaseAuthTransport(sut.adapter, transport);
  return (
    sut: sut,
    auth: auth,
    logs: logs,
    requests: requests,
    signOuts: signOuts,
    authErrors: authErrors,
    localOwner: () => localOwner,
  );
}

/// Replays GoTrue's own expiry event over the fake session's sign-out.
/// [signOutStalls] leaves the local sign-out pending past any budget.
/// [signOutHeld] holds each local sign-out after the session is gone;
/// [failedSignOuts] then fails that many, as a failed PKCE removal does.
GoTrueClient Function(GoTrueClient) _bareExpiryAuth(
  StreamController<AuthState> events, {
  bool signOutStalls = false,
  Future<void>? signOutHeld,
  int failedSignOuts = 0,
}) => (delegate) {
  var failures = failedSignOuts;
  final auth = _MockGoTrueClient();
  when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
  when(() => auth.currentSession).thenAnswer((_) => delegate.currentSession);
  when(() => auth.onAuthStateChange).thenAnswer((_) => events.stream);
  when(() => auth.signOut(scope: SignOutScope.local)).thenAnswer((_) async {
    if (signOutStalls) return _neverCompletes<void>();
    await delegate.signOut(scope: SignOutScope.local);
    if (signOutHeld != null) await signOutHeld;
    if (failures-- > 0) throw StateError('PKCE removal unavailable');
  });
  return auth;
};

/// Waits until the departing session's transition reports its end.
Future<void> _settleDeparture(List<String> logs) async {
  bool ended(String line) =>
      line.contains('trigger=token_revocation') ||
      line.contains('trigger=session_expiry');
  for (var turn = 0; turn < 2000 && !logs.any(ended); turn++) {
    await Future<void>.delayed(Duration.zero);
  }
  if (!logs.any(ended)) fail('The departing session transition never ended');
}

void _expectDepartingSlots(Map<String, String> storage, {required bool kept}) {
  expect({
    for (final key in _departingSyncSlots.keys)
      if (storage.containsKey(key)) key: storage[key],
  }, kept ? _departingSyncSlots : isEmpty);
}

/// [keptAnswer] is the refresh answer named when nothing proved revocation;
/// null expects the typed-revocation path.
void _expectDepartureEvents(List<String> logs, {required String? keptAnswer}) {
  List<String> lines(String event) =>
      logs.where((line) => line.contains('event=$event')).toList();
  final unproven = logs
      .where((line) => line.contains('reason=session_expired_unproven'))
      .toList();
  if (keptAnswer == null) {
    expect(lines('sync.auth_session.blocked'), [
      contains('reason=refresh_token_revoked'),
    ]);
    expect(lines('sync.auth_session.ok'), [
      contains('trigger=token_revocation'),
    ]);
    expect(unproven, isEmpty);
  } else {
    expect(unproven, [
      allOf(
        contains('event=sync.auth_token_refresh.degraded'),
        contains('refreshAnswer=$keptAnswer'),
      ),
    ]);
    expect(lines('sync.auth_session.ok'), [contains('trigger=session_expiry')]);
    expect(lines('sync.auth_session.blocked'), isEmpty);
  }
  _expectRefreshTokensAbsent(logs);
}

/// The answer registry keys on a digest; no form of the token reaches the log.
void _expectRefreshTokensAbsent(List<String> logs) {
  final text = logs.join('\n');
  for (final token in [_fixtureRefreshToken, 'fake-refresh-user-auth']) {
    expect(text, isNot(contains(token)));
    expect(
      text,
      isNot(contains(sha256.convert(utf8.encode(token)).toString())),
    );
    // The spelling LogValue.token writes: '-' becomes '_'.
    expect(text, isNot(contains(token.replaceAll('-', '_'))));
  }
}

void main() {
  _appleSignInTests();
  _topErrorAuthRegressions();
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
    PackageInfo.setMockInitialValues(
      appName: '',
      packageName: '',
      version: '',
      buildNumber: '638',
      buildSignature: '',
    );
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  test(
    'salt and cloud proof share concurrent bootstrap; salt readers share profile',
    () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(Uint8List(32)),
        'is_deleted': false,
        'reset_generation': 0,
      });
      final release = Completer<void>();
      var bootstraps = 0;
      var profileReads = 0;
      sut.adapter.beforeRpc = (name) async {
        if (name == 'bootstrap_sync_ciphertext_session_v4') {
          bootstraps++;
          await release.future;
        }
      };
      sut.adapter.beforeSelect = (table) {
        if (table == 'user_sync_profiles') profileReads++;
      };
      final a = sut.service.getStoredSalt();
      final b = sut.service.getStoredSalt();
      final cloud = sut.service.getCloudAccountState();
      await Future<void>.delayed(Duration.zero);
      final concurrentBootstrapCalls = bootstraps;
      release.complete();
      expect(await a, isNotNull);
      expect(await b, isNotNull);
      expect(await cloud, SyncCloudAccountState.current);
      expect(concurrentBootstrapCalls, 1);
      expect(profileReads, 2);
    },
  );

  _authReplacementRegressions();
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  test('Google server client follows the selected backend profile', () {
    expect(
      SyncAuthService.googleServerClientIdForTesting,
      DeploymentFixtures.publicGoogleWebClientId,
    );

    BackendBuildProfile.debugSelectedOverride = _internalProfile();

    expect(
      SyncAuthService.googleServerClientIdForTesting,
      DeploymentFixtures.internalStagingGoogleWebClientId,
    );
  });

  test(
    'account operation authority permanently rejects an A-to-B-to-A session',
    () async {
      final states = StreamController<AuthState>.broadcast(sync: true);
      Session? session;
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) {
          session = delegate.currentSession;
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => session?.user);
          when(() => auth.currentSession).thenAnswer((_) => session);
          when(() => auth.onAuthStateChange).thenAnswer((_) => states.stream);
          return auth;
        },
      );
      addTearDown(states.close);
      addTearDown(sut.service.dispose);
      final original = session!;
      final authority = sut.service.captureAccountOperationAuthority();
      expect(authority.isCurrent(), isTrue);
      session = Session(
        accessToken: 'synthetic-replacement',
        tokenType: 'bearer',
        user: original.user,
      );
      states.add(AuthState(AuthChangeEvent.signedIn, session));
      session = original;
      states.add(AuthState(AuthChangeEvent.signedIn, session));
      expect(authority.isCurrent(), isFalse);
      expect(authority.requireCurrent, throwsA(isA<Exception>()));
      await authority.close();
    },
  );

  test(
    'owned global sign-out refuses a session changed while departure waits',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      Session? replacement;
      final shared = <String, String>{'sync_enabled': 'true'};
      final sut = _buildAuthSut(
        sharedStorage: shared,
        useDesktopGoogleSignIn: true,
        prepareAuthDeparture: (_) async {
          started.complete();
          await release.future;
        },
        wrapAuthClient: (delegate) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => replacement ?? delegate.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => delegate.onAuthStateChange);
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      final authority = sut.service.captureAccountOperationAuthority();
      addTearDown(authority.close);
      final signout = sut.service.signOutAllDevices(authority: authority);
      final result = expectLater(signout, throwsA(isA<Exception>()));
      await started.future;
      replacement = Session(
        accessToken: 'synthetic-replacement',
        tokenType: 'bearer',
        user: sut.service.currentUser!,
      );
      release.complete();
      await result;
      expect(shared['sync_enabled'], 'true');
      expect(sut.service.currentUser, isNotNull);
    },
  );

  group('Google distribution port', () {
    test(
      'mobile uses fake native port and stops on missing ID token',
      () async {
        final port = FakeGoogleSignInPort();
        addTearDown(port.events.close);
        port.account = FakeGoogleAccount(port, idToken: null);
        final sut = _buildAuthSut(
          googleSignInPort: port,
          useDesktopGoogleSignIn: false,
        );
        addTearDown(sut.service.dispose);
        final result = await sut.service.signInWithGoogle();
        expect(result.success, isFalse);
        expect(port.calls, [
          'initialize',
          'supportsAuthenticate',
          'authenticate',
        ]);
        expect(sut.service.currentState, SyncAuthState.error);
      },
    );

    for (final global in [false, true]) {
      test(
        'mobile sign-out disconnects the fake native port: global=$global',
        () async {
          final port = FakeGoogleSignInPort();
          addTearDown(port.events.close);
          final sut = _buildAuthSut(
            googleSignInPort: port,
            useDesktopGoogleSignIn: false,
          );
          addTearDown(sut.service.dispose);
          if (global) {
            await sut.service.signOutAllDevices();
          } else {
            await sut.service.signOut();
          }
          expect(port.calls, ['initialize', 'disconnect']);
          expect(sut.service.currentState, SyncAuthState.unauthenticated);
        },
      );
    }

    test(
      'mobile account deletion revokes through the fake native port',
      () async {
        final port = FakeGoogleSignInPort();
        addTearDown(port.events.close);
        final sut = _buildAuthSut(
          googleSignInPort: port,
          useDesktopGoogleSignIn: false,
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                await deleteRemoteAccount();
                await clearAuthStorage();
                await finalizeDeletion();
                return true;
              },
        );
        addTearDown(sut.service.dispose);
        expect((await sut.service.deleteAccount()).success, isTrue);
        expect(port.calls, ['initialize', 'disconnect']);
        expect(sut.service.currentUser, isNull);
      },
    );

    test('FOSS mobile refuses Google before account departure', () async {
      var departures = 0;
      final sut = _buildAuthSut(
        googleSignInPort: foss.platformGoogleAuth.native,
        useDesktopGoogleSignIn: false,
        prepareAuthDeparture: (_) async {
          departures++;
        },
      );
      addTearDown(sut.service.dispose);
      expect(sut.service.isGoogleSignInAvailable, isFalse);
      expect((await sut.service.signInWithGoogle()).success, isFalse);
      expect(departures, 0);
    });
  });

  group('Desktop Google sign-in', () {
    test('Linux refuses fallback without owned PKCE callbacks', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final sut = _buildAuthSut(
        useDesktopGoogleSignIn: true,
        useLoopbackAuth: true,
      );
      addTearDown(sut.service.dispose);
      final result = await sut.service.signInWithGoogle();
      expect(result.errorCode, AppErrorCode.syncAuthListenerFailed);
      expect(
        await sut.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isFalse,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('stage=callback_owner'),
            contains('errorCode=sync_auth_listener_failed'),
            contains('errorRuntimeType='),
          ),
        ),
      );
    });

    test(
      'late signed-in event after timeout does not complete sign-in',
      () async {
        final server = FakeSyncServer.entitled();
        final client = server.newClient(userId: 'original-user');
        final auth = _MockGoTrueClient();
        final authStates = StreamController<AuthState>.broadcast();
        final originalUrlLauncher = UrlLauncherPlatform.instance;
        UrlLauncherPlatform.instance = _SuccessfulUrlLauncherPlatform();
        addTearDown(() {
          UrlLauncherPlatform.instance = originalUrlLauncher;
        });
        const originalUser = User(
          id: 'original-user',
          appMetadata: {},
          userMetadata: null,
          aud: 'authenticated',
          createdAt: '',
        );
        const lateUser = User(
          id: 'late-user',
          appMetadata: {},
          userMetadata: null,
          aud: 'authenticated',
          createdAt: '',
        );
        final originalSession = Session(
          accessToken: 'original-token',
          tokenType: 'bearer',
          user: originalUser,
        );
        final lateSession = Session(
          accessToken: 'late-token',
          tokenType: 'bearer',
          user: lateUser,
        );
        when(() => auth.currentUser).thenReturn(originalUser);
        when(() => auth.currentSession).thenReturn(originalSession);
        when(() => auth.onAuthStateChange).thenAnswer((_) => authStates.stream);
        when(
          () => auth.getOAuthSignInUrl(
            provider: OAuthProvider.google,
            redirectTo: any(named: 'redirectTo'),
            scopes: any(named: 'scopes'),
            queryParams: any(named: 'queryParams'),
          ),
        ).thenAnswer(
          (_) async => const OAuthResponse(
            provider: OAuthProvider.google,
            url: 'https://example.com/oauth',
          ),
        );

        final adapter = _DesktopOAuthSupabaseAdapter(client, auth);
        final storage = MockSecureStorageService();
        when(
          () => storage.localDataIdentity,
        ).thenReturn(const LocalDataIdentity.guest());
        final activatedIdentities = <String?>[];
        final service = SyncAuthService(
          supabaseClient: adapter,
          secureStorage: storage,
          useLoopbackAuth: false,
          desktopOAuthTimeout: const Duration(milliseconds: 10),
          switchLocalDataIdentity: (userId) async {
            activatedIdentities.add(userId);
            return true;
          },
        );
        addTearDown(() async {
          await service.dispose();
          await authStates.close();
        });

        final result = await service.signInWithGoogle();
        expect(result.success, isFalse);
        expect(result.error, contains('timed out'));
        expect(service.currentUser?.id, 'original-user');

        authStates.add(AuthState(AuthChangeEvent.signedIn, lateSession));
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }

        expect(service.currentUser?.id, 'original-user');
        expect(activatedIdentities, isEmpty);
        expect(adapter.requestedTables, isEmpty);
      },
    );
  });

  group('Sign-in via email + passphrase', () {
    test('on success: returns SyncAuthResult.success and emits the '
        'authenticated state on authStateStream', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final emissions = <SyncAuthState>[];
      final sub = sut.service.authStateStream.listen(emissions.add);

      final result = await sut.service.signInWithEmail(
        email: 'user-auth@test.com',
        password: 'doesnt-matter-fake-accepts-any',
      );

      // Let async state emissions flush.
      await Future<void>.delayed(Duration.zero);

      expect(result.success, isTrue);
      expect(result.user, isNotNull);
      expect(result.user!.id, 'user-auth');
      expect(
        emissions,
        containsAllInOrder([
          SyncAuthState.loading,
          SyncAuthState.authenticated,
        ]),
      );

      await sub.cancel();
    });

    test(
      'treats a never-initialized profile as legitimate first setup',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());

        // No row and no reset guard is the only legitimate new-user state.
        final result = await sut.service.signInWithEmail(
          email: 'user-auth@test.com',
          password: 'pwd',
        );

        expect(result.success, isTrue);
        expect(result.isNewUser, isTrue);
      },
    );

    test('returns isNewUser=false when the profile already has an '
        'encryption_salt', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      sut.adapter.ciphertextMigrationStatus = 'ready';

      // Pre-seed the profile so _checkIsNewUser sees an existing salt.
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'existing-salt',
      });

      final result = await sut.service.signInWithEmail(
        email: 'user-auth@test.com',
        password: 'pwd',
      );

      expect(result.success, isTrue);
      expect(result.isNewUser, isFalse);
      expect(sut.adapter.ciphertextBootstrapCalled, isTrue);
    });

    test('tombstoned profile signs out as account-wiped', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'DELETED',
        'is_deleted': true,
      });

      final result = await sut.service.signInWithEmail(
        email: 'user-auth@test.com',
        password: 'pwd',
      );

      expect(result.success, isFalse);
      expect(result.isNewUser, isFalse);
      expect(result.error, contains('account was wiped'));
      expect(sut.service.currentUser, isNull);
      expect(sut.service.currentState, SyncAuthState.unauthenticated);
    });

    test(
      'legacy missing profile with reset guard signs out as wiped',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': 'previous-salt',
          'is_deleted': false,
        });
        await sut.client.wipeAllSyncData();
        sut.client.removeProfileAfterLegacyWipe();

        final result = await sut.service.signInWithEmail(
          email: 'user-auth@test.com',
          password: 'pwd',
        );

        expect(result.success, isFalse);
        expect(result.isNewUser, isFalse);
        expect(result.error, contains('account was wiped'));
        expect(sut.service.currentUser, isNull);
        expect(sut.service.currentState, SyncAuthState.unauthenticated);
      },
    );

    test(
      'fails closed when the encryption profile lookup is unavailable',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        sut.server.injectFailure(FakeFailure.profileReadUnavailable);

        final result = await sut.service.signInWithEmail(
          email: 'user-auth@test.com',
          password: 'pwd',
        );

        expect(result.success, isFalse);
        expect(result.isNewUser, isFalse);
        expect(result.error, contains('sync profile unavailable'));
        expect(sut.service.isAuthenticated, isFalse);
        expect(sut.service.currentUser, isNull);
        expect(sut.service.currentState, SyncAuthState.unauthenticated);
        expect(
          lines,
          contains(
            allOf(
              contains('event=sync.authentication.blocked'),
              contains('flow=email_sign_in'),
              contains('errorCode=sync_auth_profile_unavailable'),
            ),
          ),
        );
      },
    );
  });

  group('Sign-in via recovery phrase (BIP-39 → email/password)', () {
    test('AnonCredentialService.deriveCredentials produces deterministic '
        '{email, password, salt} from a normalized phrase', () async {
      const phrase =
          'apple banana cherry dog elephant frog goat horse iguana jaguar';
      final svc = AnonCredentialService();

      final first = await svc.deriveCredentials(phrase);
      final second = await svc.deriveCredentials(phrase);

      expect(first.email, second.email);
      expect(first.password, second.password);
      expect(first.encryptionSalt, second.encryptionSalt);
      // Synthetic email always belongs to the anon domain.
      expect(first.email, endsWith('@anon.unboundchat.app'));

      // Fixed known answers for this synthetic phrase, computed independently
      // of the app from the documented recipe and equal to what release
      // 1.5.249+642 (commit eef264acd6) derives. Changing them means existing
      // users can no longer recover their accounts from their phrase.
      const expectedAccountId = '51714d3e-b065-56b7-86c5-7cf86ecf4f90';
      const expectedDisplayId = '51714d3e';
      const expectedSaltHex = '46c1a2145af7f8aba50db74178c1c5bd';
      const expectedLoginFingerprint =
          '56480994098f9344f8e2efd29653fc67a752bfa19271fec7b0b38c72dba1f148';
      expect(first.accountId, expectedAccountId);
      expect(first.displayId, expectedDisplayId);
      expect(first.email.split('@').first, expectedAccountId);
      expect(
        first.encryptionSalt
            .map((b) => b.toRadixString(16).padLeft(2, '0'))
            .join(),
        expectedSaltHex,
      );
      expect(
        sha256.convert(utf8.encode(first.password)).toString(),
        expectedLoginFingerprint,
      );
    });

    test('a different phrase yields different credentials', () async {
      final svc = AnonCredentialService();
      final a = await svc.deriveCredentials('one two three four');
      final b = await svc.deriveCredentials('five six seven eight');
      expect(a.email, isNot(b.email));
      expect(a.password, isNot(b.password));
    });
  });

  group('Token refresh', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    for (final deleting in [false, true]) {
      for (final refreshRevoked in [false, true]) {
        test(
          '${deleting ? 'account deletion' : 'sign-out'} completes when departure prep sees a revoked ${refreshRevoked ? 'refresh' : 'session'}',
          () async {
            final coordinator = AuthDepartureCoordinator();
            String? localOwner = 'user-auth';
            final sut = _buildAuthSut(
              sharedStorage: {'sync_encryption_salt': 'salt'},
              deviceSessionProbe: () async => false,
              prepareAuthDeparture: coordinator.prepare,
              accountReplacementCoordinator: coordinator,
              switchLocalDataIdentity: (userId) async {
                localOwner = userId;
                return true;
              },
              deleteLocalAccountAndActivateGuest:
                  ({
                    required expectedIdentity,
                    required isCurrent,
                    required canRetry,
                    required deleteRemoteAccount,
                    required confirmedRemoteIntent,
                    required clearAuthStorage,
                    required finalizeDeletion,
                  }) async {
                    await deleteRemoteAccount();
                    await clearAuthStorage();
                    localOwner = null;
                    await finalizeDeletion();
                    return true;
                  },
              wrapAuthClient: refreshRevoked
                  ? (delegate) {
                      final auth = _MockGoTrueClient();
                      when(
                        () => auth.currentUser,
                      ).thenAnswer((_) => delegate.currentUser);
                      when(
                        () => auth.currentSession,
                      ).thenAnswer((_) => delegate.currentSession);
                      when(
                        () => auth.onAuthStateChange,
                      ).thenAnswer((_) => delegate.onAuthStateChange);
                      when(() => auth.refreshSession()).thenAnswer((_) async {
                        await delegate.signOut(scope: SignOutScope.local);
                        throw const AuthApiException(
                          'Refresh Token Not Found',
                          code: 'refresh_token_not_found',
                        );
                      });
                      when(
                        () => auth.signOut(scope: SignOutScope.local),
                      ).thenAnswer(
                        (_) => delegate.signOut(scope: SignOutScope.local),
                      );
                      return auth;
                    }
                  : null,
            );
            addTearDown(sut.service.dispose);
            if (refreshRevoked) {
              (sut.adapter.auth.currentSession as dynamic).setExpiresAt(
                (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 30,
              );
            }
            await coordinator.bind(
              owner: Object(),
              prepare: () async {
                expect(await sut.service.ensureValidToken(), isFalse);
              },
            );
            if (deleting) {
              expect(
                (await sut.service.deleteAccount().timeout(
                  const Duration(seconds: 5),
                )).success,
                refreshRevoked ? isFalse : isTrue,
              );
              if (refreshRevoked) {
                expect(sut.adapter.deleteUserFunctions.invocationCount, 0);
              }
            } else {
              await sut.service.signOut().timeout(const Duration(seconds: 5));
            }
            await Future<void>.delayed(Duration.zero);
            expect(localOwner, isNull);
            expect(
              sut.storageBacking.containsKey('sync_encryption_salt'),
              isFalse,
            );
            expect(sut.service.isAuthenticated, isFalse);
            final nextSignIn = coordinator.tryBeginAccountReplacement();
            expect(nextSignIn, isNotNull);
            nextSignIn?.release();
          },
        );
      }
    }

    test(
      'pending revocation rejects repeated checks while sign-out waits',
      () async {
        final coordinator = AuthDepartureCoordinator();
        final lease = coordinator.tryBeginAccountReplacement()!;
        final sut = _buildAuthSut(
          deviceSessionProbe: () async => false,
          accountReplacementCoordinator: coordinator,
          sharedStorage: {'sync_encryption_salt': 'salt'},
        );
        addTearDown(sut.service.dispose);
        try {
          expect(
            await sut.service.ensureValidToken().timeout(
              const Duration(seconds: 5),
            ),
            isFalse,
          );
          expect(await sut.service.ensureValidToken(), isFalse);
          final signOut = sut.service.signOut();
          lease.release();
          await signOut.timeout(const Duration(seconds: 5));
          expect(sut.service.isAuthenticated, isFalse);
          expect(
            sut.storageBacking.containsKey('sync_encryption_salt'),
            isFalse,
          );
        } finally {
          lease.release();
        }
      },
    );

    test('concurrent checks share one in-flight probe', () async {
      final gate = Completer<bool>();
      var probes = 0;
      final sut = _buildAuthSut(
        deviceSessionProbe: () {
          probes++;
          return gate.future;
        },
      );
      addTearDown(sut.service.dispose);
      final first = sut.service.ensureValidToken();
      final second = sut.service.ensureValidToken();
      gate.complete(false);
      expect([await first, await second, probes], [false, false, 1]);
    });

    testWidgets('presence registration has a specific diagnosis', (
      tester,
    ) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final sut = _buildAuthSut(
        deviceRegistration: () async {
          throw StateError('PRIVATE_PRESENCE');
        },
      );
      addTearDown(sut.service.dispose);
      sut.service.startDeviceSessionMonitoring();
      await tester.pump();
      final line = logs.singleWhere(
        (line) =>
            line.contains('event=subscription.device_registration.degraded'),
      );
      expect(
        line,
        contains('errorCode=subscription_device_registration_failed'),
      );
      expect(line, contains('stage=device_presence'));
      expect(logs.join(), isNot(contains('PRIVATE_PRESENCE')));
      await tester.runAsync(sut.service.dispose);
    });

    for (final code in ['PGRST202', '404']) {
      testWidgets(
        'missing check $code stops calls and logs once for this app session',
        (tester) async {
          var probes = 0;
          var registrations = 0;
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final sut = _buildAuthSut(
            deviceSessionProbe: () async {
              probes++;
              throw PostgrestException(
                message:
                    'Could not find the function public.is_own_auth_session_live',
                code: code,
              );
            },
            deviceRegistration: () async {
              registrations++;
            },
          );
          addTearDown(sut.service.dispose);
          sut.service.startDeviceSessionMonitoring();
          await tester.pump();
          for (var i = 0; i < 5; i++) {
            await tester.pump(const Duration(seconds: 60));
          }
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          expect(await sut.service.ensureValidToken(), isTrue);
          expect(probes, 1);
          expect(registrations, 0);
          expect(
            logs.where((line) => line.contains('event=subscription.')),
            hasLength(1),
          );
          expect(
            logs.where(
              (line) => line.contains(
                'subscription.device_session_availability.observed',
              ),
            ),
            hasLength(1),
          );
          expect(
            logs.where(
              (line) =>
                  line.contains('subscription.device_session_probe.degraded'),
            ),
            isEmpty,
          );
          expect(sut.service.isAuthenticated, isTrue);
          await tester.runAsync(sut.service.dispose);
        },
      );
    }

    testWidgets(
      'rollback stops a working monitor for the rest of this app run',
      (tester) async {
        var probes = 0;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sut = _buildAuthSut(
          deviceSessionProbe: () async {
            probes++;
            if (probes == 1) return true;
            throw const PostgrestException(
              message: 'RPC missing',
              code: 'PGRST202',
            );
          },
        );
        addTearDown(sut.service.dispose);
        sut.service.startDeviceSessionMonitoring();
        await tester.pump();
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(seconds: 60));
        }
        expect(probes, 2);
        expect(
          logs.where((line) => line.contains('event=subscription.')),
          hasLength(1),
        );
        expect(sut.service.isAuthenticated, isTrue);
        await tester.runAsync(sut.service.dispose);
        // A new client is a cold start and must try the capability again.
        var newProbes = 0;
        final restarted = _buildAuthSut(
          deviceSessionProbe: () async {
            newProbes++;
            return true;
          },
        );
        addTearDown(restarted.service.dispose);
        expect(await restarted.service.ensureValidToken(), isTrue);
        expect(newProbes, 1);
      },
    );

    testWidgets('transient probe errors retry but warnings are rate limited', (
      tester,
    ) async {
      var probes = 0;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final sut = _buildAuthSut(
        deviceSessionProbe: () async {
          probes++;
          throw const PostgrestException(
            message: 'temporary outage',
            code: '503',
          );
        },
      );
      addTearDown(sut.service.dispose);
      sut.service.startDeviceSessionMonitoring();
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(seconds: 60));
      }
      expect(probes, 6);
      expect(
        logs.join(),
        contains('errorCode=subscription_device_session_probe_failed'),
      );
      expect(logs.join(), contains('providerCode=503'));
      expect(
        logs.where(
          (line) => line.contains('subscription.device_session_probe.degraded'),
        ),
        hasLength(1),
      );
      expect(
        logs.where((line) => line.contains('device_session_availability')),
        isEmpty,
      );
      expect(sut.service.isAuthenticated, isTrue);
      await tester.runAsync(sut.service.dispose);
    });

    testWidgets('signed-out monitoring owns no periodic timer', (tester) async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      await tester.runAsync(() => sut.client.signOut());
      sut.service.startDeviceSessionMonitoring();
      await tester.pump();
      expect(sut.service.isAuthenticated, isFalse);
      // The widget-test timer check runs before teardown. A Guest timer is
      // a failure even though teardown would eventually dispose the service.
    });
    testWidgets('presence writes are throttled and background polling stops', (
      tester,
    ) async {
      var probes = 0;
      var writes = 0;
      final sut = _buildAuthSut(
        deviceSessionProbe: () async {
          probes++;
          return true;
        },
        deviceRegistration: () async {
          writes++;
        },
      );
      addTearDown(sut.service.dispose);
      sut.service.startDeviceSessionMonitoring();
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(seconds: 60));
      }
      expect(probes, 4);
      expect(writes, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(minutes: 5));
      expect(probes, 4);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(probes, 5);
      expect(writes, 2);
      await tester.runAsync(sut.service.dispose);
    });
    test(
      'bare GoTrue sessionExpired event activates Guest and keeps the salt',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        String? localOwner = 'user-auth';
        final sut = _buildAuthSut(
          sharedStorage: {'sync_encryption_salt': 'salt'},
          switchLocalDataIdentity: (userId) async {
            localOwner = userId;
            return true;
          },
          wrapAuthClient: (delegate) {
            final auth = _MockGoTrueClient();
            when(
              () => auth.currentUser,
            ).thenAnswer((_) => delegate.currentUser);
            when(
              () => auth.currentSession,
            ).thenAnswer((_) => delegate.currentSession);
            when(() => auth.onAuthStateChange).thenAnswer((_) => events.stream);
            when(
              () => auth.signOut(scope: SignOutScope.local),
            ).thenAnswer((_) => delegate.signOut(scope: SignOutScope.local));
            return auth;
          },
        );
        addTearDown(sut.service.dispose);
        await sut.client.signOut();
        events.add(
          const AuthState(
            AuthChangeEvent.signedOut,
            null,
            signOutReason: SignOutReason.sessionExpired,
          ),
        );
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        await _settleDeparture(logs);
        expect(localOwner, isNull);
        // No transport recorded a typed revocation of the departing token.
        expect(sut.storageBacking.containsKey('sync_encryption_salt'), isTrue);
        _expectDepartureEvents(logs, keptAnswer: 'none');
      },
    );
    for (final (name, refreshToken, answer, keptAnswer) in [
      (
        'a typed denial of its own refresh token erases',
        'fake-refresh-user-auth',
        _refreshAnswer(400, _refreshNotFound),
        null,
      ),
      (
        'a typed denial of another refresh token keeps',
        'fake-refresh-other',
        _refreshAnswer(400, _refreshNotFound),
        'none',
      ),
      (
        'a 5xx answer to its own refresh token keeps',
        'fake-refresh-user-auth',
        http.Response('upstream unavailable', 503),
        'unavailable',
      ),
    ]) {
      test('bare sessionExpired event after $name the slots', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        String? localOwner = 'user-auth';
        final sut = _buildAuthSut(
          sharedStorage: {..._departingSyncSlots},
          switchLocalDataIdentity: (userId) async {
            localOwner = userId;
            return true;
          },
          wrapAuthClient: _bareExpiryAuth(events),
        );
        addTearDown(sut.service.dispose);
        final transport = SupabasePublicKeyClient(
          SupabasePublicKey('fixture-public-key'),
          MockClient((_) async => answer),
        );
        addTearDown(transport.close);
        registerSupabaseAuthTransport(sut.adapter, transport);
        final carried = await transport.post(
          Uri.parse(
            'https://fixture.invalid/auth/v1/token?grant_type=refresh_token',
          ),
          body: jsonEncode({'refresh_token': refreshToken}),
        );
        expect(carried.statusCode, answer.statusCode);
        await sut.client.signOut();
        events.add(
          const AuthState(
            AuthChangeEvent.signedOut,
            null,
            signOutReason: SignOutReason.sessionExpired,
          ),
        );
        await _settleDeparture(logs);
        expect(localOwner, isNull);
        expect(sut.service.isAuthenticated, isFalse);
        _expectDepartingSlots(sut.storageBacking, kept: keptAnswer != null);
        _expectDepartureEvents(logs, keptAnswer: keptAnswer);
      });
    }
    for (final (name, signOutStalls, endEvent, errorCode) in [
      (
        'failed Guest activation',
        false,
        'sync.auth_session.failed',
        'operation_invalid_state',
      ),
      (
        'stalled local sign-out',
        true,
        'sync.authentication.timed_out',
        'sync_push_outcome_unknown',
      ),
    ]) {
      test('bare sessionExpired event after a 429 with a $name keeps the '
          'slots and reports a session_expiry failure', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final activations = <String?>[];
        final sut = _buildAuthSut(
          sharedStorage: {..._departingSyncSlots},
          // The 10 ms write budget ends the stalled sign-out.
          timeouts: signOutStalls ? _tinyAuthTimeouts : const SyncTimeouts(),
          switchLocalDataIdentity: (userId) async {
            activations.add(userId);
            return false;
          },
          wrapAuthClient: _bareExpiryAuth(events, signOutStalls: signOutStalls),
        );
        addTearDown(sut.service.dispose);
        final transport = SupabasePublicKeyClient(
          SupabasePublicKey('fixture-public-key'),
          MockClient(
            (_) async =>
                _refreshAnswer(429, {'code': 'over_request_rate_limit'}),
          ),
        );
        addTearDown(transport.close);
        registerSupabaseAuthTransport(sut.adapter, transport);
        final carried = await transport.post(
          Uri.parse(
            'https://fixture.invalid/auth/v1/token?grant_type=refresh_token',
          ),
          body: jsonEncode({'refresh_token': 'fake-refresh-user-auth'}),
        );
        expect(carried.statusCode, 429);
        await sut.client.signOut();
        events.add(
          const AuthState(
            AuthChangeEvent.signedOut,
            null,
            signOutReason: SignOutReason.sessionExpired,
          ),
        );
        // The write budget runs on a real timer; zero-delay turns may not
        // reach it. Bounded to one second.
        for (var wait = 0; signOutStalls && wait < 100; wait++) {
          if (logs.any((line) => line.contains('stage=sdk_sign_out'))) break;
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await _settleDeparture(logs);
        List<String> lines(String event) =>
            logs.where((line) => line.contains('event=$event')).toList();
        expect(activations, signOutStalls ? isEmpty : [null]);
        expect(sut.service.currentState, SyncAuthState.error);
        _expectDepartingSlots(sut.storageBacking, kept: true);
        _expectRefreshTokensAbsent(logs);
        expect(
          logs.where(
            (line) => line.contains('reason=session_expired_unproven'),
          ),
          [
            allOf(
              contains('event=sync.auth_token_refresh.degraded'),
              contains('refreshAnswer=rate_limited'),
            ),
          ],
        );
        expect(lines(endEvent).where((line) => line.contains('trigger=')), [
          allOf(
            contains('trigger=session_expiry'),
            contains('errorCode=$errorCode'),
          ),
        ]);
        expect(lines('sync.auth_session.blocked'), isEmpty);
        expect(lines('sync.auth_session.ok'), isEmpty);
      });
    }
    for (final (name, deniedToken, keptAnswer) in [
      ("another account's typed denial keeps", 'fake-refresh-previous', 'none'),
      ('its own typed denial erases', 'fake-refresh-user-auth', null),
    ]) {
      test('sessionExpired during an ordinary sign-out whose Guest switch '
          'fails: $name the slots', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final events = StreamController<AuthState>.broadcast();
        addTearDown(events.close);
        final hold = Completer<void>();
        final activations = <String?>[];
        final sut = _buildAuthSut(
          sharedStorage: {..._departingSyncSlots},
          // The sign-out's own switch fails; the expiry's switch succeeds.
          switchLocalDataIdentity: (userId) async {
            activations.add(userId);
            return activations.length > 1;
          },
          wrapAuthClient: _bareExpiryAuth(events, signOutHeld: hold.future),
        );
        addTearDown(sut.service.dispose);
        final transport = SupabasePublicKeyClient(
          SupabasePublicKey('fixture-public-key'),
          MockClient((_) async => _refreshAnswer(400, _refreshNotFound)),
        );
        addTearDown(transport.close);
        registerSupabaseAuthTransport(sut.adapter, transport);
        final carried = await transport.post(
          Uri.parse(
            'https://fixture.invalid/auth/v1/token?grant_type=refresh_token',
          ),
          body: jsonEncode({'refresh_token': deniedToken}),
        );
        expect(carried.statusCode, 400);
        final signOut = sut.service.signOut();
        for (
          var turn = 0;
          turn < 200 && sut.service.currentUser != null;
          turn++
        ) {
          await Future<void>.delayed(Duration.zero);
        }
        // The sign-out's SDK step cleared memory and holds.
        expect(sut.service.currentUser, isNull);
        // Another account's held originless expiry arrives now.
        events.add(
          const AuthState(
            AuthChangeEvent.signedOut,
            null,
            signOutReason: SignOutReason.sessionExpired,
          ),
        );
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        // The expiry transition waits for the sign-out's departure lease;
        // only the sign-out's own sync cleanup has named a trigger.
        expect(activations, isEmpty);
        expect(
          logs.where(
            (line) =>
                line.contains('trigger=') &&
                !line.contains('trigger=sync_local_cleanup'),
          ),
          isEmpty,
        );
        hold.complete();
        await expectLater(signOut, throwsStateError);
        await _settleDeparture(logs);
        expect(activations, [null, null]);
        _expectDepartingSlots(sut.storageBacking, kept: keptAnswer != null);
        _expectDepartureEvents(logs, keptAnswer: keptAnswer);
        // The posted token reaches no line raw, as a log token, or hashed.
        for (final spelling in [
          deniedToken,
          deniedToken.replaceAll('-', '_'),
          sha256.convert(utf8.encode(deniedToken)).toString(),
        ]) {
          expect(logs.where((line) => line.contains(spelling)), isEmpty);
        }
      });
    }
    test('sessionExpired during an ordinary sign-out whose PKCE removal '
        'fails: the sign-out completes and erases the slots itself', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final events = StreamController<AuthState>.broadcast();
      addTearDown(events.close);
      final hold = Completer<void>();
      final activations = <String?>[];
      final sut = _buildAuthSut(
        sharedStorage: {..._departingSyncSlots},
        switchLocalDataIdentity: (userId) async {
          activations.add(userId);
          return true;
        },
        wrapAuthClient: _bareExpiryAuth(
          events,
          signOutHeld: hold.future,
          failedSignOuts: 1,
        ),
      );
      addTearDown(sut.service.dispose);
      final signOut = sut.service.signOut();
      for (
        var turn = 0;
        turn < 200 && sut.service.currentUser != null;
        turn++
      ) {
        await Future<void>.delayed(Duration.zero);
      }
      // The sign-out's SDK step cleared memory and holds.
      expect(sut.service.currentUser, isNull);
      // A held originless expiry arrives now.
      events.add(
        const AuthState(
          AuthChangeEvent.signedOut,
          null,
          signOutReason: SignOutReason.sessionExpired,
        ),
      );
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      // The expiry transition waits for the sign-out's departure lease;
      // only the sign-out's own sync cleanup has named a trigger.
      expect(activations, isEmpty);
      expect(
        logs.where(
          (line) =>
              line.contains('trigger=') &&
              !line.contains('trigger=sync_local_cleanup'),
        ),
        isEmpty,
      );
      hold.complete();
      await expectLater(signOut, completes);
      await _settleDeparture(logs);
      List<String> lines(String event) =>
          logs.where((line) => line.contains('event=$event')).toList();
      expect(activations, [null, null]);
      _expectDepartingSlots(sut.storageBacking, kept: false);
      expect(lines('sync.auth_session.failed'), [
        allOf(contains('stage=sdk_sign_out'), contains('sessionRemoved=true')),
      ]);
      expect(lines('sync.auth_session.ok'), [
        contains('scope=device'),
        contains('trigger=session_expiry'),
      ]);
      expect(lines('sync.auth_session.blocked'), isEmpty);
      expect(
        logs.where((line) => line.contains('reason=session_expired_unproven')),
        [contains('refreshAnswer=none')],
      );
    });
    test(
      'SDK timer refresh answered 429 rate limit keeps the departing slots',
      () async {
        final fixture = await _refreshEvidenceSut(
          answer: () async => _refreshAnswer(429, {
            'code': 'over_request_rate_limit',
            'msg': 'Request rate limit reached',
          }),
        );
        fixture.auth.startAutoRefresh();
        await _settleDeparture(fixture.logs);
        expect(fixture.requests, hasLength(1));
        expect(fixture.signOuts.first, SignOutReason.sessionExpired);
        expect(fixture.localOwner(), isNull);
        expect(fixture.sut.service.isAuthenticated, isFalse);
        _expectDepartingSlots(fixture.sut.storageBacking, kept: true);
        _expectDepartureEvents(fixture.logs, keptAnswer: 'rate_limited');
      },
    );
    for (final (name, answer, keptAnswer) in [
      (
        'typed refresh_token_not_found erases',
        _refreshAnswer(400, _refreshNotFound),
        null,
      ),
      (
        'typed refresh_token_already_used erases',
        _refreshAnswer(400, {
          'code': 'refresh_token_already_used',
          'msg': 'Invalid Refresh Token: Already Used',
        }),
        null,
      ),
      (
        'legacy error_code refresh_token_not_found erases',
        _refreshAnswer(400, {
          'error_code': 'refresh_token_not_found',
          'msg': 'Invalid Refresh Token: Refresh Token Not Found',
        }, typed: false),
        null,
      ),
      (
        'an untyped 400 keeps',
        _refreshAnswer(400, {'msg': 'Invalid Refresh Token'}),
        'rejected',
      ),
      ('an empty error body keeps', _refreshAnswer(400, null), 'unreadable'),
      (
        'an answer without a session keeps',
        _refreshAnswer(200, <String, Object>{}),
        'accepted',
      ),
    ]) {
      test('SDK timer refresh with $name the departing slots', () async {
        final fixture = await _refreshEvidenceSut(answer: () async => answer);
        fixture.auth.startAutoRefresh();
        await _settleDeparture(fixture.logs);
        expect(fixture.requests, hasLength(1));
        expect(fixture.signOuts.first, SignOutReason.sessionExpired);
        expect(fixture.localOwner(), isNull);
        expect(fixture.sut.service.isAuthenticated, isFalse);
        _expectDepartingSlots(
          fixture.sut.storageBacking,
          kept: keptAnswer != null,
        );
        _expectDepartureEvents(fixture.logs, keptAnswer: keptAnswer);
      });
    }
    test('SDK timer refresh answered already_used while the session is valid, '
        'then 429 for the same token, erases the departing slots', () async {
      final answers = [
        _refreshAnswer(400, {
          'code': 'refresh_token_already_used',
          'msg': 'Invalid Refresh Token: Already Used',
        }),
        _refreshAnswer(429, {
          'code': 'over_request_rate_limit',
          'msg': 'Request rate limit reached',
        }),
      ];
      // Inside the timer's 40 s refresh window and outside GoTrue's 30 s
      // expiry margin, so GoTrue keeps the session after already_used.
      final fixture = await _refreshEvidenceSut(
        // 39 s left: refreshes on the first tick; isExpired only after 8-9 s.
        sessionSecondsLeft: 39,
        answer: () async => answers.removeAt(0),
      );
      bool departed(String line) =>
          line.contains('trigger=token_revocation') ||
          line.contains('trigger=session_expiry');
      fixture.auth.startAutoRefresh();
      for (var turn = 0; turn < 2000 && fixture.requests.isEmpty; turn++) {
        await Future<void>.delayed(Duration.zero);
      }
      for (var turn = 0; turn < 5; turn++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(fixture.requests, hasLength(1));
      expect(fixture.signOuts, isEmpty);
      expect(fixture.auth.currentSession?.refreshToken, _fixtureRefreshToken);
      expect(fixture.logs.where(departed), isEmpty);
      _expectDepartingSlots(fixture.sut.storageBacking, kept: true);
      // The server already ended this token's chain. A 429 is decided
      // before the server reads the token, so it cannot undo that proof.
      // Restarting the timer, as on app resume, runs the next tick at once.
      fixture.auth.startAutoRefresh();
      await _settleDeparture(fixture.logs);
      expect(
        fixture.requests.map((request) => request.body),
        List.filled(2, jsonEncode({'refresh_token': _fixtureRefreshToken})),
      );
      expect(fixture.signOuts.first, SignOutReason.sessionExpired);
      expect(fixture.localOwner(), isNull);
      expect(fixture.sut.service.isAuthenticated, isFalse);
      _expectDepartingSlots(fixture.sut.storageBacking, kept: false);
      _expectDepartureEvents(fixture.logs, keptAnswer: null);
    });
    for (final (name, answer, keptAnswer) in [
      ('typed denial erases', _refreshAnswer(400, _refreshNotFound), null),
      (
        '429 keeps',
        _refreshAnswer(429, {'code': 'over_request_rate_limit'}),
        'rate_limited',
      ),
    ]) {
      test('refresh $name after the read deadline passed', () async {
        final release = Completer<void>();
        final fixture = await _refreshEvidenceSut(
          timeouts: const SyncTimeouts(read: Duration(milliseconds: 5)),
          answer: () async {
            await release.future;
            return answer;
          },
        );
        expect(await fixture.sut.service.ensureValidToken(), isFalse);
        expect(fixture.requests, hasLength(1));
        expect(fixture.signOuts, isEmpty);
        release.complete();
        await _settleDeparture(fixture.logs);
        expect(fixture.signOuts.first, SignOutReason.sessionExpired);
        expect(fixture.localOwner(), isNull);
        _expectDepartingSlots(
          fixture.sut.storageBacking,
          kept: keptAnswer != null,
        );
        _expectDepartureEvents(fixture.logs, keptAnswer: keptAnswer);
      });
    }
    test('startup recovery refresh answered 429 keeps the slots', () async {
      final fixture = await _refreshEvidenceSut(
        autoRefreshToken: true,
        initialSession: false,
        partitionUserId: 'user-auth',
        answer: () async =>
            _refreshAnswer(429, {'code': 'over_request_rate_limit'}),
      );
      await expectLater(
        fixture.auth.recoverSession(_expiredUserAuthSession()),
        throwsA(
          isA<AuthApiException>().having((x) => x.statusCode, 'status', '429'),
        ),
      );
      await _settleDeparture(fixture.logs);
      expect(fixture.requests, hasLength(1));
      expect(fixture.signOuts.first, SignOutReason.sessionExpired);
      expect(fixture.localOwner(), isNull);
      _expectDepartingSlots(fixture.sut.storageBacking, kept: true);
      // The service never held the restored session, so no answer binds it.
      _expectDepartureEvents(fixture.logs, keptAnswer: 'none');
    });
    test(
      'restoring an expired session without auto-refresh keeps the slots',
      () async {
        final fixture = await _refreshEvidenceSut(
          initialSession: false,
          partitionUserId: 'user-auth',
          answer: () async => throw StateError('No refresh expected'),
        );
        await expectLater(
          fixture.auth.recoverSession(_expiredUserAuthSession()),
          throwsA(
            isA<AuthException>().having(
              (x) => x.code,
              'code',
              ErrorCode.sessionExpired.code,
            ),
          ),
        );
        // GoTrue also reports this expiry as a stream error, which invalidates
        // the departure's session evidence; nothing proves revocation.
        bool reported(String line) =>
            line.contains('event=sync.authentication.failed') &&
            line.contains('flow=auth_callback');
        for (var turn = 0; turn < 2000; turn++) {
          if (turn > 200 && fixture.logs.any(reported)) break;
          await Future<void>.delayed(Duration.zero);
        }
        expect(fixture.logs.where(reported), hasLength(1));
        expect(fixture.requests, isEmpty);
        expect(fixture.signOuts.first, SignOutReason.sessionExpired);
        expect(fixture.authErrors, [
          isA<AuthException>().having(
            (x) => x.code,
            'code',
            ErrorCode.sessionExpired.code,
          ),
        ]);
        _expectDepartingSlots(fixture.sut.storageBacking, kept: true);
        expect(
          fixture.logs.where(
            (line) =>
                line.contains('event=sync.auth_session.blocked') ||
                line.contains('trigger=token_revocation'),
          ),
          isEmpty,
        );
      },
    );
    test('probe timeout permits API work and retains local sign-in', () async {
      final sut = _buildAuthSut(
        timeouts: const SyncTimeouts(read: Duration(milliseconds: 5)),
        deviceSessionProbe: () => Completer<bool>().future,
      );
      addTearDown(sut.service.dispose);
      expect(await sut.service.ensureValidToken(), isTrue);
      expect(sut.service.isAuthenticated, isTrue);
    });

    test(
      'expired token is refreshed before the server session probe',
      () async {
        final events = <String>[];
        final sut = _buildAuthSut(
          authBoundaryEvents: events,
          deviceSessionProbe: () async {
            events.add('session-probe');
            if (!events.contains('provider-refresh')) {
              throw const PostgrestException(
                message: 'JWT expired',
                code: '401',
              );
            }
            return true;
          },
        );
        addTearDown(sut.service.dispose);
        (sut.adapter.auth.currentSession as dynamic).setExpiresAt(
          (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 30,
        );
        expect(await sut.service.ensureValidToken(), isTrue);
        expect(events, ['provider-refresh', 'session-probe']);
      },
    );

    testWidgets('monitor checks every 60 seconds with sync off', (
      tester,
    ) async {
      var checks = 0;
      var live = true;
      final sut = _buildAuthSut(
        deviceSessionProbe: () async {
          checks++;
          return live;
        },
      );
      addTearDown(sut.service.dispose);
      sut.service.startDeviceSessionMonitoring();
      await tester.pump();
      expect(checks, 1);
      live = false;
      await tester.pump(const Duration(seconds: 60));
      await tester.pump();
      expect(checks, 2);
      expect(sut.service.isAuthenticated, isFalse);
      await tester.runAsync(sut.service.dispose);
    });

    testWidgets('wake-up checks now; disposal stops later checks', (
      tester,
    ) async {
      var checks = 0;
      final sut = _buildAuthSut(
        deviceSessionProbe: () async {
          checks++;
          return true;
        },
      );
      sut.service.startDeviceSessionMonitoring();
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(checks, 2);
      await tester.runAsync(sut.service.dispose);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 60));
      expect(checks, 2);
    });

    test('a late denial cannot sign out a replacement token', () async {
      final probe = Completer<bool>();
      Session? replacement;
      final sut = _buildAuthSut(
        deviceSessionProbe: () => probe.future,
        wrapAuthClient: (delegate) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => replacement ?? delegate.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => delegate.onAuthStateChange);
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      final check = sut.service.ensureValidToken();
      replacement = Session(
        accessToken: 'new-access-token',
        tokenType: 'bearer',
        user: sut.service.currentUser!,
        expiresIn: 3600,
      );
      probe.complete(false);
      expect(await check, isFalse);
      expect(sut.service.isAuthenticated, isTrue);
    });

    test('a stale refresh rejection cannot sign out a new session', () async {
      final refresh = Completer<AuthResponse>();
      Session? replacement;
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => replacement ?? delegate.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => delegate.onAuthStateChange);
          when(() => auth.refreshSession()).thenAnswer((_) => refresh.future);
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      (sut.adapter.auth.currentSession as dynamic).setExpiresAt(
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 30,
      );
      final check = sut.service.ensureValidToken();
      replacement = Session(
        accessToken: 'replacement-after-refresh',
        tokenType: 'bearer',
        user: sut.service.currentUser!,
        expiresIn: 3600,
      );
      refresh.completeError(
        const AuthApiException(
          'Refresh Token Not Found',
          code: 'refresh_token_not_found',
          statusCode: '401',
        ),
      );
      expect(await check, isFalse);
      expect(sut.service.isAuthenticated, isTrue);
      expect(sut.service.currentState, SyncAuthState.authenticated);
    });

    test(
      'revocation does not wait for a remote departure it can no longer do',
      () async {
        final sut = _buildAuthSut(
          deviceSessionProbe: () async => false,
          prepareAuthDeparture: (_) async => throw StateError('revoked auth'),
        );
        addTearDown(sut.service.dispose);
        expect(await sut.service.ensureValidToken(), isFalse);
        await Future<void>.delayed(Duration.zero);
        expect(sut.service.isAuthenticated, isFalse);
      },
    );

    test(
      'server revocation signs out even with an unexpired access token',
      () async {
        final sut = _buildAuthSut(deviceSessionProbe: () async => false);
        addTearDown(sut.service.dispose);
        expect(await sut.service.ensureValidToken(), isFalse);
        await Future<void>.delayed(Duration.zero);
        expect(sut.service.isAuthenticated, isFalse);
        expect(sut.service.currentState, SyncAuthState.unauthenticated);
      },
    );

    test('offline probe permits API work and retains local sign-in', () async {
      final sut = _buildAuthSut(
        deviceSessionProbe: () async => throw StateError('offline'),
      );
      addTearDown(sut.service.dispose);
      expect(await sut.service.ensureValidToken(), isTrue);
      expect(sut.service.isAuthenticated, isTrue);
    });

    test(
      'missing migration permits API work and retains local sign-in',
      () async {
        final sut = _buildAuthSut(
          deviceSessionProbe: () async => throw const PostgrestException(
            message: 'RPC missing',
            code: 'PGRST202',
          ),
        );
        addTearDown(sut.service.dispose);
        expect(await sut.service.ensureValidToken(), isTrue);
        expect(sut.service.isAuthenticated, isTrue);
      },
    );
    test('refresh removal still deletes salt and activates Guest', () async {
      String? localOwner = 'user-auth';
      final sut = _buildAuthSut(
        sharedStorage: {'sync_encryption_salt': 'salt', 'sync_enabled': 'true'},
        switchLocalDataIdentity: (userId) async {
          localOwner = userId;
          return true;
        },
        wrapAuthClient: (delegate) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => delegate.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => delegate.onAuthStateChange);
          when(() => auth.refreshSession()).thenAnswer((_) async {
            await delegate.signOut(scope: SignOutScope.local);
            throw const AuthApiException(
              'Refresh Token Not Found',
              code: 'refresh_token_not_found',
            );
          });
          when(
            () => auth.signOut(scope: SignOutScope.local),
          ).thenAnswer((_) => delegate.signOut(scope: SignOutScope.local));
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      (sut.adapter.auth.currentSession as dynamic).setExpiresAt(
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 30,
      );
      expect(await sut.service.ensureValidToken(), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(sut.storageBacking.containsKey('sync_encryption_salt'), isFalse);
      expect(localOwner, isNull);
    });
    testWidgets(
      'hung probe is unknown and polling resumes without a zone error',
      (tester) async {
        var checks = 0;
        final sut = _buildAuthSut(
          timeouts: const SyncTimeouts(read: Duration(milliseconds: 5)),
          deviceSessionProbe: () {
            checks++;
            return Completer<bool>().future;
          },
        );
        addTearDown(sut.service.dispose);
        sut.service.startDeviceSessionMonitoring();
        await tester.pump(const Duration(milliseconds: 10));
        await tester.pump();
        expect(sut.service.isAuthenticated, isTrue);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 60));
        await tester.pump(const Duration(milliseconds: 10));
        expect(checks, greaterThanOrEqualTo(2));
        expect(tester.takeException(), isNull);
        await tester.runAsync(sut.service.dispose);
      },
    );
    test('refresh timeout returns false without throwing', () async {
      final sut = _buildAuthSut(
        timeouts: const SyncTimeouts(read: Duration(milliseconds: 5)),
        wrapAuthClient: (delegate) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => delegate.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => delegate.onAuthStateChange);
          when(
            () => auth.refreshSession(),
          ).thenAnswer((_) => Completer<AuthResponse>().future);
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      (sut.adapter.auth.currentSession as dynamic).setExpiresAt(
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 30,
      );
      expect(await sut.service.ensureValidToken(), isFalse);
      expect(sut.service.isAuthenticated, isTrue);
    });

    /// Test scope:
    /// `ensureValidToken()` only fires `refreshSession` when
    /// `expiresIn < 300` seconds. To exercise that path the test needs
    /// to flip the FakeSession's `expiresAt` to a value close to "now".
    /// Because `Session.expiresAt` lacks a public setter, the test
    /// reaches through the dynamic-typed `currentSession` getter.

    test('ensureValidToken() returns true after refreshing when the '
        'access token is about to expire (<5 min)', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      // Force the session to claim it expires in 30 seconds, but keep
      // the underlying fake client authenticated — production calls
      // refreshSession through the fake which is a no-op when not
      // expired, and ensureValidToken returns true.
      final session = sut.adapter.auth.currentSession;
      (session as dynamic).setExpiresAt(
        (DateTime.now().millisecondsSinceEpoch ~/ 1000) + 30,
      );

      final ok = await sut.service.ensureValidToken();
      expect(
        ok,
        isTrue,
        reason:
            'short-expiry session should trigger refresh and '
            'return true',
      );
    });

    test('returns true without refresh when the token has plenty of life '
        'left (>= 5 minutes)', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      // Default session expires in 1 hour. No refresh needed.
      final ok = await sut.service.ensureValidToken();
      expect(ok, isTrue);
      // The fake should still be authenticated (no expireSession was
      // called, so refreshSession isn't necessary).
      expect(sut.client.isAuthenticated, isTrue);
    });
  });

  group('Token expiry surfaces in authStateStream', () {
    test('when the underlying session signs out, authStateStream emits '
        'unauthenticated', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final emissions = <SyncAuthState>[];
      final sub = sut.service.authStateStream.listen(emissions.add);

      await sut.client.signOut();
      // Allow microtask + stream propagation.
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      expect(emissions, contains(SyncAuthState.unauthenticated));
      await sub.cancel();
    });
  });

  group('dispose', () {
    test('cancels the Supabase auth listener so upstream events after '
        'dispose do not emit on authStateStream', () async {
      final sut = _buildAuthSut();

      final emissions = <SyncAuthState>[];
      final sub = sut.service.authStateStream.listen(emissions.add);

      // Flush any setup emissions.
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      emissions.clear();

      await sut.service.dispose();

      // Trigger an upstream auth event AFTER dispose. Pre-fix this path
      // drove _onAuthStateChange which then added to a closed
      // StreamController and threw StateError. Post-fix the subscription
      // is cancelled, so the event is dropped at the Supabase layer and
      // authStateStream sees nothing new.
      sut.client.expireSession();
      await sut.client.refreshSession();
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      expect(
        emissions,
        isEmpty,
        reason: 'no emission should land on authStateStream after dispose',
      );
      await sub.cancel();
    });

    test('closes authStateStream so listeners receive `done`', () async {
      final sut = _buildAuthSut();

      bool done = false;
      final sub = sut.service.authStateStream.listen(
        (_) {},
        onDone: () => done = true,
      );

      await sut.service.dispose();
      for (var i = 0; i < 5; i++) {
        await Future<void>.delayed(Duration.zero);
      }

      expect(
        done,
        isTrue,
        reason: 'dispose() should signal `done` on authStateStream',
      );
      await sub.cancel();
    });

    test('is idempotent — calling dispose twice does not throw', () async {
      final sut = _buildAuthSut();
      await sut.service.dispose();
      // Would throw if the subscription weren't nulled or the controller
      // weren't close-tolerant on a second pass.
      await sut.service.dispose();
    });
  });

  group('Sync-enabled flag', () {
    test('isSyncEnabled defaults to false', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      expect(await sut.service.isSyncEnabled(), isFalse);
    });

    test(
      'setSyncEnabled(true) persists and isSyncEnabled returns it',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.service.setSyncEnabled(true);
        expect(await sut.service.isSyncEnabled(), isTrue);
        await sut.service.setSyncEnabled(false);
        expect(await sut.service.isSyncEnabled(), isFalse);
      },
    );
  });

  group('Cloud account validity', () {
    test('isCloudAccountValid returns true with a healthy profile', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'OK',
        'is_deleted': false,
      });
      expect(await sut.service.isCloudAccountValid(), isTrue);
    });

    test('isCloudAccountValid returns false when is_deleted=true', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'OK',
        'is_deleted': true,
      });
      expect(await sut.service.isCloudAccountValid(), isFalse);
    });

    test('isCloudAccountValid returns false when encryption_salt is the '
        'DELETED placeholder', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'DELETED',
        'is_deleted': false,
      });
      expect(await sut.service.isCloudAccountValid(), isFalse);
    });
  });

  group('Cloud account state', () {
    test('y7bpj S5 foreign zone value preserves result and backfill', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      await _installActiveSyncProfile(sut);
      final state = await runZoned(
        () => sut.service.getCloudAccountState(),
        zoneValues: {#syncCloudAccountProbeRetirement: 1},
      );

      expect(state, SyncCloudAccountState.current);
      expect(await sut.service.getStoredResetGeneration() == 0, isTrue);
    });

    test(
      'y7bpj S5 timed-out bootstrap sends once and never backfills',
      () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final release = Completer<void>();
        final settled = Completer<void>();
        var sends = 0;
        sut.adapter.beforeRpc = (name) {
          if (name != 'bootstrap_sync_ciphertext_session_v4') return null;
          sends++;
          return release.future;
        };
        sut.adapter.afterRpc = (name) {
          if (name == 'bootstrap_sync_ciphertext_session_v4') {
            settled.complete();
          }
        };

        final timedOut = await sut.service.getCloudAccountState().then(
          (_) => false,
          onError: (Object error) => error is BoundedRemoteTimeout,
        );
        expect(timedOut, isTrue);
        release.complete();
        await settled.future;
        await Future<void>.delayed(Duration.zero);

        expect(sends, 1);
        expect(await sut.service.getStoredResetGeneration() == null, isTrue);
        expect(
          logs
              .where(
                (line) => line.contains('event=sync.cloud_account.timed_out'),
              )
              .length,
          1,
        );
      },
    );

    test(
      'cloud state uses legacy sync independently of dormant Cloud authority',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final rpcs = <String>[];
        final tables = <String>[];
        sut.adapter.beforeRpc = (name) {
          rpcs.add(name);
        };
        sut.adapter.beforeSelect = (name) {
          tables.add(name);
        };
        expect(
          await sut.service.getCloudAccountState(),
          SyncCloudAccountState.current,
        );
        expect(rpcs, ['bootstrap_sync_ciphertext_session_v4']);
        expect(tables, ['user_sync_profiles']);
      },
    );

    for (final code in [
      'PGRST202',
      'PGRST204',
      'PGRST205',
      '55000',
      'PRIVATE_PROVIDER_CODE',
    ]) {
      test('cloud state preserves real rejection provider code $code', () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        sut.adapter.beforeRpc = (_) => throw PostgrestException(
          code: code,
          message: 'PRIVATE_BACKEND_REJECTION',
        );
        await expectLater(
          sut.service.getCloudAccountState(),
          throwsA(isA<SyncReasonException>()),
        );
        final failure = logs.singleWhere(
          (line) => line.contains('event=sync.cloud_account.failed'),
        );
        expect(
          failure,
          contains(
            'providerCode=${code == 'PRIVATE_PROVIDER_CODE' ? 'unrecognized' : code.toLowerCase()}',
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_BACKEND_REJECTION')));
        expect(logs.join(), isNot(contains('PRIVATE_PROVIDER_CODE')));
      });
    }
    test('a busy database degrades the cloud read and still retries', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      await _installActiveSyncProfile(sut);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var bootstrapCalls = 0;
      sut.adapter.beforeRpc = (name) {
        if (name != 'bootstrap_sync_ciphertext_session_v4') return;
        bootstrapCalls++;
        throw const PostgrestException(
          code: '55P03',
          message: 'PRIVATE_BUSY_BODY',
        );
      };
      await expectLater(
        sut.service.getCloudAccountState(),
        throwsA(
          isA<SyncReasonException>().having(
            (error) => error.reason,
            'reason',
            SyncStatusReason.accountValidityCheckFailed,
          ),
        ),
      );
      final degraded = logs.singleWhere(
        (line) => line.contains('event=sync.cloud_account.degraded'),
      );
      expect(degraded, contains('operation=cloud_state_read'));
      expect(degraded, contains('reason=remote_database_busy'));
      expect(degraded, contains('errorCode=remote_database_busy'));
      expect(degraded, contains('providerCode=55_p03'));
      expect(degraded, contains('operationId='));
      expect(degraded, contains('elapsedMs='));
      expect(logs.join(), isNot(contains('sync.cloud_account.failed')));
      expect(logs.join(), isNot(contains('PRIVATE_BUSY_BODY')));
      expect(bootstrapCalls, 1);
    });
    test(
      'deletion refusal is blocked before bounded reports a failure',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        sut.adapter.beforeRpc = (_) => throw const PostgrestException(
          code: '55000',
          message: 'account_deletion_in_progress',
        );
        await expectLater(
          sut.service.getCloudAccountState(),
          throwsA(isA<SyncReasonException>()),
        );
        expect(logs.join(), contains('event=sync.cloud_account.blocked'));
        expect(logs.join(), contains('errorCode=account_deletion_in_progress'));
        expect(logs.join(), isNot(contains('.failed')));
      },
    );

    test(
      'reading salt leaves a reset pending until explicit adoption',
      () async {
        final initiator = _buildAuthSut();
        addTearDown(() => initiator.service.dispose());
        await _advanceServerResetGeneration(initiator);
        final observer = _buildAuthSut(
          syncServer: initiator.server,
          sharedStorage: {
            'sync_reset_generation': '0',
            'sync_encryption_salt': 'active-salt',
          },
        );
        addTearDown(() => observer.service.dispose());
        expect(await observer.service.getStoredSalt(), everyElement(7));
        expect(observer.storageBacking['sync_reset_generation'], '0');
        expect(observer.storageBacking['sync_encryption_salt'], 'active-salt');
        expect(
          await observer.service.getCloudAccountState(),
          SyncCloudAccountState.reauthenticationRequired,
        );
      },
    );

    test('active profile with a newer generation requires reauthentication '
        'without changing identity', () async {
      final initiator = _buildAuthSut();
      addTearDown(() => initiator.service.dispose());
      await _advanceServerResetGeneration(initiator);

      final identitySwitches = <String?>[];
      final observer = _buildAuthSut(
        syncServer: initiator.server,
        sharedStorage: {
          'sync_reset_generation': '0',
          'sync_encryption_salt': 'active-salt',
        },
        switchLocalDataIdentity: (userId) async {
          identitySwitches.add(userId);
          return true;
        },
      );
      addTearDown(() => observer.service.dispose());

      expect(
        await observer.service.getCloudAccountState(),
        SyncCloudAccountState.reauthenticationRequired,
      );
      expect(observer.service.currentUser, isNotNull);
      expect(observer.client.isAuthenticated, isTrue);
      expect(identitySwitches, isEmpty);
      expect(
        observer.storageBacking['sync_reset_generation'],
        '0',
        reason: 'a stale stored generation must not be silently adopted',
      );
    });

    test(
      'generation reauthentication identity stays unadopted until cloud-wins',
      () async {
        final initiator = _buildAuthSut();
        addTearDown(() => initiator.service.dispose());
        await _advanceServerResetGeneration(initiator);

        final observer = _buildAuthSut(
          syncServer: initiator.server,
          sharedStorage: {
            'sync_reset_generation': '0',
            'sync_encryption_salt': 'active-salt',
          },
        );
        addTearDown(() => observer.service.dispose());

        final identity = await observer.service
            .readGenerationReauthenticationIdentity();

        expect(identity.fromGeneration, 0);
        expect(identity.toGeneration, 1);
        expect(identity.salt, everyElement(7));
        expect(observer.storageBacking['sync_reset_generation'], '0');
        expect(observer.storageBacking['sync_encryption_salt'], 'active-salt');
        expect(
          await observer.service.getCloudAccountState(),
          SyncCloudAccountState.reauthenticationRequired,
          reason: 'the old generation remains the sync gate before a choice',
        );

        await observer.service.adoptGenerationReauthenticationIdentity(
          identity,
        );

        expect(observer.storageBacking['sync_reset_generation'], '1');
        expect(
          observer.storageBacking['sync_encryption_salt'],
          base64Encode(identity.salt),
        );
        expect(
          await observer.service.getCloudAccountState(),
          SyncCloudAccountState.current,
        );
      },
    );

    test(
      'generation identity adoption rejects a second reset during the choice',
      () async {
        final initiator = _buildAuthSut();
        addTearDown(() => initiator.service.dispose());
        await _advanceServerResetGeneration(initiator);
        final observer = _buildAuthSut(
          syncServer: initiator.server,
          sharedStorage: {
            'sync_reset_generation': '0',
            'sync_encryption_salt': 'active-salt',
          },
        );
        addTearDown(() => observer.service.dispose());
        final identity = await observer.service
            .readGenerationReauthenticationIdentity();

        await _advanceServerResetGenerationAgain(initiator);

        await expectLater(
          observer.service.adoptGenerationReauthenticationIdentity(identity),
          throwsStateError,
        );
        expect(observer.storageBacking['sync_reset_generation'], '0');
        expect(observer.storageBacking['sync_encryption_salt'], 'active-salt');
      },
    );

    test(
      'missing profile with a retained reset guard is account wiped',
      () async {
        final initiator = _buildAuthSut();
        addTearDown(() => initiator.service.dispose());
        await _installActiveSyncProfile(initiator);
        expect((await initiator.service.wipeAllRemoteData()).success, isTrue);
        initiator.client.removeProfileAfterLegacyWipe();

        final observer = _buildAuthSut(syncServer: initiator.server);
        addTearDown(() => observer.service.dispose());

        expect(
          await observer.service.getCloudAccountState(),
          SyncCloudAccountState.accountWiped,
        );
        expect(observer.service.currentUser, isNotNull);
        expect(observer.client.isAuthenticated, isTrue);
      },
    );

    test(
      'attachment probe leaves reset-generation storage read-only',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final operation = AttachmentSyncOperation(
          () => true,
          'read_only_probe',
        );
        expect(
          await operation.run(sut.service.ensureCurrentResetGeneration),
          isTrue,
        );
        expect(sut.storageBacking['sync_reset_generation'], isNull);
        expect(await sut.service.ensureCurrentResetGeneration(), isTrue);
        expect(sut.storageBacking['sync_reset_generation'], '0');
      },
    );

    test(
      'retired attachment probe cannot sign out the reopened account',
      () async {
        var departures = 0;
        var signOuts = 0;
        Session? successor;
        late GoTrueClient wrappedAuth;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sut = _buildAuthSut(
          prepareAuthDeparture: (_) async {
            departures++;
          },
          sharedStorage: {'sync_reset_generation': '0'},
          wrapAuthClient: (delegate) {
            final auth = _MockGoTrueClient();
            wrappedAuth = auth;
            when(
              () => auth.currentSession,
            ).thenAnswer((_) => successor ?? delegate.currentSession);
            when(
              () => auth.currentUser,
            ).thenAnswer((_) => successor?.user ?? delegate.currentUser);
            when(
              () => auth.onAuthStateChange,
            ).thenAnswer((_) => delegate.onAuthStateChange);
            when(() => auth.signOut(scope: SignOutScope.local)).thenAnswer((
              _,
            ) async {
              signOuts++;
              successor = null;
            });
            return auth;
          },
        );
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final selected = Completer<void>();
        final reply = Completer<void>();
        sut.adapter.beforeSelect = (table) async {
          if (table != 'user_sync_profiles' || selected.isCompleted) return;
          selected.complete();
          await reply.future;
        };
        final operation = AttachmentSyncOperation(() => true, 'probe');
        final probe = operation.run(sut.service.ensureCurrentResetGeneration);
        final rejected = expectLater(
          probe,
          throwsA(same(AttachmentSyncOperation.cancelled)),
        );
        await selected.future.timeout(const Duration(seconds: 5));
        final stopped = operation.stop();
        successor = Session(
          accessToken: 'replacement-attachment-test-session',
          tokenType: 'bearer',
          user: sut.service.currentUser!,
        );
        await sut.client.writeProfile({'is_deleted': true});
        reply.complete();
        await rejected;
        await stopped;

        expect(sut.client.isAuthenticated, isTrue);
        expect(sut.storageBacking['sync_reset_generation'], '0');
        expect(departures, 0);
        expect(signOuts, 0);
        expect(wrappedAuth.currentSession, same(successor));
        expect(
          logs.where(
            (line) => line.contains('reason=stale_cloud_state_evidence'),
          ),
          hasLength(1),
        );
      },
    );

    test(
      'a current attachment wipe signs out once despite cancellation',
      () async {
        var departures = 0;
        final sut = _buildAuthSut(
          prepareAuthDeparture: (_) async {
            departures++;
          },
        );
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        await sut.client.writeProfile({'is_deleted': true});
        final operation = AttachmentSyncOperation(() => true, 'current_probe');
        late Future<bool> probe;
        final phase = operation.run(
          () => probe = sut.service.ensureCurrentResetGeneration(),
        );
        await expectLater(
          phase,
          throwsA(same(AttachmentSyncOperation.cancelled)),
        );
        expect(await probe, isFalse);
        expect(sut.client.isAuthenticated, isFalse);
        expect(departures, 1);
      },
    );

    test(
      'attachment probe cannot queue a wipe behind another departure',
      () async {
        var departures = 0;
        final coordinator = AuthDepartureCoordinator();
        final sut = _buildAuthSut(
          accountReplacementCoordinator: coordinator,
          prepareAuthDeparture: (_) async {
            departures++;
          },
        );
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        await sut.client.writeProfile({'is_deleted': true});
        final replacement = coordinator.tryBeginAccountReplacement()!;
        final queued = coordinator.beginAuthDeparture();
        final operation = AttachmentSyncOperation(() => true, 'queued_probe');
        try {
          expect(
            await operation
                .run(sut.service.ensureCurrentResetGeneration)
                .timeout(const Duration(seconds: 5)),
            isFalse,
          );
        } finally {
          replacement.release();
          (await queued).release();
        }
        expect(sut.client.isAuthenticated, isTrue);
        expect(departures, 0);
      },
    );

    for (final stage in ['bootstrap', 'profile']) {
      for (final failure in [
        const SocketException('fixture offline'),
        http.ClientException('fixture offline'),
        const SyncReasonException(SyncStatusReason.networkErrorWillRetry),
      ]) {
        test(
          'reset generation $stage retains offline ${failure.runtimeType}',
          () async {
            final sut = _buildAuthSut();
            addTearDown(sut.service.dispose);
            await _installActiveSyncProfile(sut);
            if (stage == 'bootstrap') {
              sut.adapter.beforeRpc = (_) => throw failure;
            } else {
              sut.adapter.beforeSelect = (_) => throw failure;
            }
            await expectLater(
              sut.service.ensureCurrentResetGeneration(),
              throwsA(
                isA<SyncReasonException>().having(
                  (e) => e.reason,
                  'reason',
                  SyncStatusReason.networkErrorWillRetry,
                ),
              ),
            );
            expect(sut.service.currentUser, isNotNull);
          },
        );
      }
      test(
        'cloud state $stage Postgrest error is typed and retains identity',
        () async {
          final sut = _buildAuthSut();
          addTearDown(sut.service.dispose);
          await _installActiveSyncProfile(sut);
          if (stage == 'bootstrap') {
            sut.adapter.beforeRpc = (_) =>
                throw const PostgrestException(message: 'unavailable');
          } else {
            sut.adapter.beforeSelect = (_) =>
                throw const PostgrestException(message: 'unavailable');
          }
          final typed = throwsA(
            isA<SyncReasonException>().having(
              (error) => error.reason,
              'reason',
              SyncStatusReason.accountValidityCheckFailed,
            ),
          );
          await expectLater(sut.service.getCloudAccountState(), typed);
          await expectLater(sut.service.ensureCurrentResetGeneration(), typed);
          expect(sut.service.currentUser, isNotNull);
          expect(sut.client.isAuthenticated, isTrue);
        },
      );
    }

    test('authoritative tombstone is account wiped', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'DELETED',
        'is_deleted': true,
      });

      expect(
        await sut.service.getCloudAccountState(),
        SyncCloudAccountState.accountWiped,
      );
      expect(sut.service.currentUser, isNotNull);
      expect(sut.client.isAuthenticated, isTrue);
    });

    test('a wiped read refuses the wipe once its session changed', () async {
      Session? replacement;
      final shared = <String, String>{'sync_enabled': 'true'};
      final sut = _buildAuthSut(
        sharedStorage: shared,
        wrapAuthClient: (delegate) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => delegate.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => replacement ?? delegate.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => delegate.onAuthStateChange);
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'DELETED',
        'is_deleted': true,
      });

      final read = await sut.service.readCloudAccountState();
      addTearDown(read.authority.close);
      expect(read.state, SyncCloudAccountState.accountWiped);
      expect(read.authority.isCurrent(), isTrue);

      replacement = Session(
        accessToken: 'synthetic-replacement',
        tokenType: 'bearer',
        user: sut.service.currentUser!,
      );

      expect(read.authority.isCurrent(), isFalse);
      await expectLater(
        sut.service.handleCloudAccountWiped(authority: read.authority),
        throwsA(isA<SyncAuthContextChanged>()),
      );
      expect(sut.client.isAuthenticated, isTrue);
      expect(shared['sync_enabled'], 'true');
    });

    test('a wiped read signs out the session it was read under', () async {
      final shared = <String, String>{'sync_enabled': 'true'};
      final sut = _buildAuthSut(sharedStorage: shared);
      addTearDown(sut.service.dispose);
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'DELETED',
        'is_deleted': true,
      });

      final read = await sut.service.readCloudAccountState();
      addTearDown(read.authority.close);
      expect(read.state, SyncCloudAccountState.accountWiped);

      await sut.service.handleCloudAccountWiped(authority: read.authority);

      expect(sut.service.currentUser, isNull);
      expect(shared.containsKey('sync_enabled'), isFalse);
    });

    test('missing profile without a reset guard requires setup', () async {
      final identitySwitches = <String?>[];
      final sut = _buildAuthSut(
        switchLocalDataIdentity: (userId) async {
          identitySwitches.add(userId);
          return true;
        },
      );
      addTearDown(() => sut.service.dispose());

      expect(
        await sut.service.getCloudAccountState(),
        SyncCloudAccountState.setupRequired,
      );
      expect(sut.service.currentUser, isNotNull);
      expect(sut.client.isAuthenticated, isTrue);
      expect(identitySwitches, isEmpty);
    });

    test(
      'completed owned wipe stays recoverable until replacement identity commits',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await _installActiveSyncProfile(sut);
        expect((await sut.service.wipeAllRemoteData()).success, isTrue);
        expect(
          await sut.service.getCloudAccountState(),
          SyncCloudAccountState.ownedResetPending,
        );
        expect(
          sut.storageBacking.containsKey('sync_pending_remote_wipe'),
          isTrue,
        );
        expect(
          await sut.service.storeEncryptionIdentity(
            salt: Uint8List.fromList(List<int>.filled(32, 7)),
            verifierCiphertext: 'replacement-verifier',
            verifierNonce: 'replacement-nonce',
          ),
          isNull,
        );
        expect(
          sut.storageBacking.containsKey('sync_pending_remote_wipe'),
          isFalse,
        );
        expect(
          await sut.service.getCloudAccountState(),
          SyncCloudAccountState.current,
        );
        expect(sut.client.isAuthenticated, isTrue);
      },
    );

    test('this device pending tombstone is owned reset pending', () async {
      final blobs = _RetryableBlobStore(failDeletes: true)
        ..objects['user-auth/blob-a'] = Uint8List.fromList([1]);
      final sut = _buildAuthSut(blobStore: blobs, legacyBlobStore: blobs);
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);

      expect((await sut.service.wipeAllRemoteData()).success, isFalse);
      expect(
        await sut.service.getCloudAccountState(),
        SyncCloudAccountState.ownedResetPending,
      );
      expect(sut.service.currentUser, isNotNull);
      expect(sut.client.isAuthenticated, isTrue);
    });

    test('profile lookup failure is typed without changing identity', () async {
      final identitySwitches = <String?>[];
      final sut = _buildAuthSut(
        switchLocalDataIdentity: (userId) async {
          identitySwitches.add(userId);
          return true;
        },
      );
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);
      sut.server.injectFailure(FakeFailure.profileReadUnavailable);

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
      expect(sut.service.currentUser, isNotNull);
      expect(sut.client.isAuthenticated, isTrue);
      expect(identitySwitches, isEmpty);
    });
  });

  group('hasCloudData', () {
    test('returns false when no conversations exist', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);
      expect(await sut.service.hasCloudData(), isFalse);
    });

    test('returns true when at least one active conversation exists', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(
            syncId: 'conv-data',
            encryptedContent: 'ct',
            nonce: 'n',
            revision: 1,
          ),
        ],
      );
      expect(await sut.service.hasCloudData(), isTrue);
    });
  });

  group('departing sync slot erasure', () {
    const slots = ['sync_key_material_v2', 'sync_derived_key', 'sync_key_salt'];
    for (final (route, unreadableSlot) in [
      ('revoked session', 'sync_reset_generation'),
      ('device sign-out', 'sync_pending_encryption_identity'),
      ('global sign-out', 'sync_pending_remote_wipe'),
      ('cloud-wipe sign-out', 'sync_reset_generation'),
      ('account deletion', 'sync_reset_generation'),
    ]) {
      test(
        '$route erases sync slots despite unreadable recovery metadata',
        () async {
          final backing = <String, String>{
            for (final slot in slots) slot: 'synthetic-slot-value',
            'sync_enabled': 'true',
            'sync_encryption_salt': 'synthetic-salt',
            'sync_pending_encryption_identity': 'synthetic-journal',
          };
          var activeDataErased = false;
          final sut = _buildAuthSut(
            sharedStorage: backing,
            deleteLocalAccountAndActivateGuest:
                ({
                  required expectedIdentity,
                  required isCurrent,
                  required canRetry,
                  required deleteRemoteAccount,
                  required confirmedRemoteIntent,
                  required clearAuthStorage,
                  required finalizeDeletion,
                }) async {
                  await deleteRemoteAccount();
                  await clearAuthStorage();
                  // Model the partition controller's active account erase.
                  backing.clear();
                  activeDataErased = true;
                  await finalizeDeletion();
                  return true;
                },
          );
          addTearDown(sut.service.dispose);
          when(
            () => sut.storage.read(unreadableSlot),
          ).thenThrow(StateError('recovery read unavailable'));
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          switch (route) {
            case 'revoked session':
              await sut.service.handleRevokedSession();
            case 'device sign-out':
              await expectLater(sut.service.signOut(), completes);
            case 'global sign-out':
              await expectLater(sut.service.signOutAllDevices(), completes);
            case 'cloud-wipe sign-out':
              await expectLater(
                sut.service.handleCloudAccountWiped(),
                completes,
              );
            case 'account deletion':
              final result = await sut.service.deleteAccount();
              expect(activeDataErased, isTrue);
              expect(result.success, isTrue);
          }

          expect(backing.keys.toSet().intersection(slots.toSet()), isEmpty);
          expect(backing, isNot(contains('sync_pending_encryption_identity')));
          expect(sut.service.currentUser, isNull);
          verifyNever(() => sut.storage.read(unreadableSlot));
          expect(
            logs,
            isNot(contains(contains('event=sync.auth_session.failed'))),
          );
        },
      );
    }

    test('device sign-out reports a secure delete failure', () async {
      final backing = {for (final slot in slots) slot: 'synthetic-slot-value'};
      final sut = _buildAuthSut(sharedStorage: backing);
      addTearDown(sut.service.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final error = StateError('secure delete unavailable');
      when(() => sut.storage.delete(slots.first)).thenThrow(error);

      await expectLater(sut.service.signOut(), throwsA(same(error)));

      expect(backing.keys, unorderedEquals(slots));
      expect(logs, contains(contains('event=sync.encryption_key.failed')));
      expect(logs, contains(contains('event=sync.auth_session.failed')));
    });
  });

  group('handleCloudAccountWiped', () {
    test(
      'clears local sync-enabled flag and emits unauthenticated state',
      () async {
        final shared = <String, String>{'sync_enabled': 'true'};
        final sut = _buildAuthSut(sharedStorage: shared);
        addTearDown(() => sut.service.dispose());

        final emissions = <SyncAuthState>[];
        final sub = sut.service.authStateStream.listen(emissions.add);

        await sut.service.handleCloudAccountWiped();

        // sync_enabled should be cleared by _clearLocalSyncData.
        expect(shared.containsKey('sync_enabled'), isFalse);
        for (var i = 0; i < 3; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(emissions, contains(SyncAuthState.unauthenticated));
        await sub.cancel();
      },
    );
  });

  group('isAnonymousAccount', () {
    test('returns true for synthetic @anon.unboundchat.app emails', () async {
      final sut = _buildAuthSut(email: '12345678@anon.unboundchat.app');
      addTearDown(() => sut.service.dispose());
      expect(sut.service.isAnonymousAccount, isTrue);
    });

    test('returns false for regular emails', () async {
      final sut = _buildAuthSut(email: 'real-user@example.com');
      addTearDown(() => sut.service.dispose());
      expect(sut.service.isAnonymousAccount, isFalse);
    });
  });

  group('Encryption identity + stored-salt round-trip', () {
    for (final network in [false, true]) {
      final name = network
          ? 'a server failure as failed'
          : 'a switching partition once, as degraded';
      test('salt probe reports $name', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sut = _buildAuthSut(
          partitionStatus: network
              ? null
              : () => LocalDataPartitionStatus.switching,
        );
        addTearDown(() => sut.service.dispose());
        if (network) {
          sut.server.injectFailure(FakeFailure.profileReadUnavailable);
        }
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
        final probe = container.listen(hasSyncSaltProvider, (_, _) {});
        await pumpEventQueue();
        expect(
          probe.read().error,
          network
              ? isA<FakePostgrestException>()
              : isA<SyncOwnershipException>().having(
                  (error) => error.failure,
                  'failure',
                  SyncOwnershipFailure.partitionNotReady,
                ),
        );
        final identity = logs
            .where((line) => line.contains('event=sync.encryption_identity.'))
            .toList();
        final failed = identity.where(
          (line) => line.contains('event=sync.encryption_identity.failed'),
        );
        if (network) {
          // Both owners keep their failed row for a real remote failure.
          expect(failed.where((l) => l.contains('stage=salt_read')), [
            anything,
          ]);
          expect(failed.where((l) => l.contains('step=salt_check')), [
            anything,
          ]);
          return;
        }
        expect(failed, isEmpty);
        expect(identity, [
          allOf(
            contains('event=sync.encryption_identity.degraded'),
            contains('step=salt_check'),
            contains('errorCode=sync_partition_not_ready'),
          ),
        ]);
      });
    }

    test(
      'unavailable salt lookup throws and does not become missing salt',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': base64Encode(List<int>.filled(32, 7)),
          'is_deleted': false,
        });
        final before = Map<String, String>.from(sut.storageBacking);
        sut.server.injectFailure(FakeFailure.profileReadUnavailable);
        await expectLater(
          sut.service.getStoredSalt(),
          throwsA(isA<FakePostgrestException>()),
        );
        expect(sut.storageBacking, before);
        expect(await sut.service.getStoredSalt(), isNotNull);
      },
    );

    test(
      'retry admitted before a same-account session change leaves the owned tuple intact',
      () async {
        final states = StreamController<AuthState>.broadcast(sync: true);
        Session? session;
        final sut = _buildAuthSut(
          wrapAuthClient: (delegate) {
            session = delegate.currentSession;
            final auth = _MockGoTrueClient();
            when(() => auth.currentUser).thenAnswer((_) => session?.user);
            when(() => auth.currentSession).thenAnswer((_) => session);
            when(() => auth.onAuthStateChange).thenAnswer((_) => states.stream);
            return auth;
          },
        );
        addTearDown(states.close);
        addTearDown(sut.service.dispose);

        const slot = 'sync_pending_encryption_identity';
        final salt = Uint8List.fromList(List.filled(32, 12));
        sut.storageBacking[slot] = jsonEncode({
          'owner': sut.client.userId,
          'revision': 'synthetic-current-revision',
          'generation': 0,
          'salt': base64Encode(salt),
          'ciphertext': 'synthetic-verifier',
          'nonce': 'synthetic-nonce',
        });
        final before = Map.of(sut.storageBacking);
        final original = session!;
        final operation = await sut.service
            .captureEncryptionIdentityOperation();
        addTearDown(operation.close);
        final pending = await sut.service.getPendingEncryptionIdentity(
          operation: operation,
        );
        expect(pending?.salt, orderedEquals(salt));

        session = Session(
          accessToken: 'synthetic-new-session',
          tokenType: 'bearer',
          user: original.user,
        );
        states.add(AuthState(AuthChangeEvent.signedIn, session));
        session = original;
        states.add(AuthState(AuthChangeEvent.signedIn, session));

        final requests = <String>[];
        sut.adapter.beforeRpc = (name) {
          requests.add(name);
        };
        await expectLater(
          sut.service.retryPendingEncryptionIdentity(operation: operation),
          throwsA(isA<SyncAuthContextChanged>()),
        );
        expect(requests, isNot(contains('initialize_own_sync_encryption_v3')));
        expect(sut.storageBacking, before);
        expect(await sut.client.readProfile(), isNull);

        expect(await sut.service.retryPendingEncryptionIdentity(), isNull);
        expect(
          requests.where((name) => name == 'initialize_own_sync_encryption_v3'),
          hasLength(1),
        );
        expect(sut.storageBacking, isNot(contains(slot)));
        expect(
          (await sut.client.readProfile())?['verifier_ciphertext'],
          'synthetic-verifier',
        );
      },
    );

    test(
      'guarded key cleanup refuses a native retry after authority closes',
      () async {
        final logs = captureServiceFailureLogs();
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        final provider =
            NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
              () => SyncEncryptionService(secureStorage: sut.storage),
            );
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final encryption = container.read(provider.notifier);
        const slot = 'sync_key_material_v2';
        final before = {
          slot: 'synthetic-current-key',
          'sync_derived_key': 'synthetic-legacy-key',
          'sync_key_salt': 'synthetic-salt',
          'sync_pending_encryption_identity': jsonEncode({
            'owner': sut.client.userId,
            'revision': 'synthetic-revision',
            'generation': 0,
            'salt': base64Encode(List.filled(32, 4)),
            'ciphertext': 'synthetic-verifier',
            'nonce': 'synthetic-nonce',
          }),
        };
        sut.storageBacking.addAll(before);
        final operation = await sut.service
            .captureEncryptionIdentityOperation();
        addTearDown(operation.close);
        final attempts = <String>[];
        when(() => sut.storage.delete(slot)).thenAnswer((_) async {
          checkSyncStorageDelete(sut.storage);
          attempts.add('first-attempt');
          // The first native attempt failed before removing the slot.
          await operation.close();
          checkSyncStorageDelete(sut.storage);
          attempts.add('retry');
          sut.storageBacking.remove(slot);
        });

        await expectLater(
          operation.guardKeyMaterial(
            () => encryption.clearKey(checkWrite: operation.checkKeyWrite),
          ),
          throwsA(isA<SyncAuthContextChanged>()),
        );
        expect(attempts, ['first-attempt']);
        expect(sut.storageBacking, before);
        verifyNever(() => sut.storage.delete('sync_key_salt'));
        expect(logs, contains(contains('step=persisted_clear')));
      },
    );

    test(
      'a changed revision rejects the captured retry without touching its successor',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        const slot = 'sync_pending_encryption_identity';
        final entry = {
          'owner': sut.client.userId,
          'revision': 'old',
          'generation': 0,
          'salt': base64Encode(List.filled(32, 12)),
          'ciphertext': 'synthetic-verifier',
          'nonce': 'synthetic-nonce',
        };
        sut.storageBacking[slot] = jsonEncode(entry);
        final operation = await sut.service
            .captureEncryptionIdentityOperation();
        addTearDown(operation.close);
        final successor = jsonEncode({...entry, 'revision': 'successor'});
        sut.storageBacking[slot] = successor;

        await expectLater(
          sut.service.retryPendingEncryptionIdentity(operation: operation),
          throwsA(isA<SyncAuthContextChanged>()),
        );
        expect(sut.storageBacking, {slot: successor});
        expect(await sut.client.readProfile(), isNull);
      },
    );

    test(
      'a missing or paused owner-bound endpoint keeps the tuple pending',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        final capture = SilentErrorLogCapture()..install();
        addTearDown(capture.clear);
        final requests = <String>[];
        var code = 'PGRST202';
        sut.adapter.beforeRpc = (name) {
          requests.add(name);
          throw PostgrestException(code: code, message: 'synthetic refusal');
        };
        final salt = Uint8List.fromList(List.filled(32, 12));
        final error = await sut.service.storeEncryptionIdentity(
          salt: salt,
          verifierCiphertext: 'synthetic',
          verifierNonce: 'synthetic-nonce',
        );
        expect(error, contains('confirmation is pending'));
        final pending = Map.of(sut.storageBacking);
        code = 'PT503';
        expect(
          await sut.service.retryPendingEncryptionIdentity(),
          contains('confirmation is pending'),
        );
        expect(sut.storageBacking, pending);
        expect(await sut.client.readProfile(), isNull);
        expect(requests, List.filled(2, 'initialize_own_sync_encryption_v3'));
        expect(capture.lines, contains(contains('stage=commit_confirmation')));
      },
    );

    test('storeEncryptionIdentity persists salt and verifier', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final saltBytes = List<int>.generate(32, (i) => i + 1);
      final error = await sut.service.storeEncryptionIdentity(
        salt: Uint8List.fromList(saltBytes),
        verifierCiphertext: 'cipher-text',
        verifierNonce: 'nonce-text',
      );

      expect(error, isNull);
      expect(sut.storageBacking.containsKey('sync_encryption_salt'), isTrue);
      final profile = await sut.client.readProfile();
      expect(profile!['verifier_ciphertext'], 'cipher-text');
      expect(profile['verifier_nonce'], 'nonce-text');

      final fetched = await sut.service.getStoredSalt();
      expect(fetched, isNotNull);
      expect(fetched!.toList(), saltBytes);
    });

    test('getStoredSalt never writes the local identity cache', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      final saltBytes = List<int>.generate(32, (index) => index + 1);
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(saltBytes),
        'is_deleted': false,
        'reset_generation': 3,
      });
      when(
        () => sut.storage.write('sync_encryption_salt', any()),
      ).thenThrow(StateError('simulated secure storage failure'));

      final fetched = await sut.service.getStoredSalt();

      expect(fetched, isNotNull);
      expect(fetched, orderedEquals(saltBytes));
      expect(sut.service.lastError, isNull);
      verifyNever(() => sut.storage.write('sync_encryption_salt', any()));
      verifyNever(() => sut.storage.write('sync_reset_generation', any()));
    });

    test(
      'keeps the committed tuple pending when local salt caching fails',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        when(
          () => sut.storage.write('sync_encryption_salt', any()),
        ).thenThrow(StateError('simulated secure storage failure'));
        final salt = Uint8List.fromList(
          List<int>.generate(32, (index) => index + 1),
        );

        final error = await sut.service.storeEncryptionIdentity(
          salt: salt,
          verifierCiphertext: 'committed-verifier',
          verifierNonce: 'committed-nonce',
        );

        final profile = await sut.client.readProfile();
        expect(error, contains('confirmation is pending'));
        expect(
          sut.storageBacking.containsKey('sync_pending_encryption_identity'),
          isTrue,
        );
        expect(profile!['encryption_salt'], base64Encode(salt));
        expect(profile['verifier_ciphertext'], 'committed-verifier');
        expect(profile['verifier_nonce'], 'committed-nonce');
      },
    );

    test(
      'reconciles an identity when the committed RPC response is lost',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        sut.server.injectFailure(FakeFailure.encryptionIdentityResponseLost);
        final salt = Uint8List.fromList(
          List<int>.generate(32, (index) => index + 1),
        );

        final error = await sut.service.storeEncryptionIdentity(
          salt: salt,
          verifierCiphertext: 'committed-verifier',
          verifierNonce: 'committed-nonce',
        );

        expect(error, isNull);
        expect(
          sut.storageBacking.containsKey('sync_pending_encryption_identity'),
          isFalse,
        );
        final profile = await sut.client.readProfile();
        expect(profile!['encryption_salt'], base64Encode(salt));
        expect(profile['verifier_ciphertext'], 'committed-verifier');
        expect(profile['verifier_nonce'], 'committed-nonce');
      },
    );

    for (final outcome in ['matching', 'mismatched', 'unreadable']) {
      test(
        'reset recovery preserves legacy journal safety for a $outcome profile',
        () async {
          const generationSlot = 'sync_reset_generation';
          const journalSlot = 'sync_pending_encryption_identity';
          const wipeSlot = 'sync_pending_remote_wipe';
          final salt = base64Encode(List<int>.filled(32, 7));
          const ciphertext = 'legacy-verifier';
          const nonce = 'legacy-verifier-nonce';
          final backing = <String, String>{};
          final sut = _buildAuthSut(sharedStorage: backing);
          addTearDown(sut.service.dispose);
          await _installActiveSyncProfile(sut);
          final wipe = await sut.client.wipeAllSyncData();
          final resetNonce = wipe['reset_nonce'] as String;
          final before = {
            generationSlot: '1',
            journalSlot: jsonEncode({
              'salt': salt,
              'ciphertext': ciphertext,
              'nonce': nonce,
            }),
            wipeSlot: jsonEncode({
              'generation': 1,
              'nonce': resetNonce,
              'blob_cleanup_pending': false,
            }),
          };
          backing.addAll(before);
          await sut.client.writeProfile({
            'id': sut.client.userId,
            'reset_generation': 1,
            'is_deleted': false,
            'encryption_salt': salt,
            'verifier_ciphertext': ciphertext,
            'verifier_nonce': outcome == 'mismatched' ? 'other-nonce' : nonce,
          });
          sut.client.completeEncryptionIdentityInitialization(
            resetNonce: resetNonce,
            resetGeneration: 1,
          );
          if (outcome == 'unreadable') {
            sut.server.injectFailure(FakeFailure.profileReadUnavailable);
          }
          final sends = <String>[];
          sut.adapter.beforeRpc = (name) {
            if (name.startsWith('initialize_own_sync_encryption')) {
              sends.add(name);
            }
          };
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final error = await sut.service.retryPendingEncryptionIdentity();

          expect(sends, isEmpty);
          if (outcome == 'matching') {
            expect(error, isNull);
            expect(backing, {
              generationSlot: '1',
              'sync_encryption_salt': salt,
            });
          } else {
            expect(error, contains('confirmation is pending'));
            expect(backing, before);
            expect(
              logs,
              contains(
                allOf(
                  contains('event=sync.encryption_identity.degraded'),
                  contains(
                    outcome == 'mismatched'
                        ? 'stage=legacy_reconciliation_mismatch'
                        : 'stage=reconciliation_query',
                  ),
                ),
              ),
            );
          }
        },
      );
    }

    test('retries an exact identity staged by a previous process', () async {
      final salt = Uint8List.fromList(
        List<int>.generate(32, (index) => index + 1),
      );
      final storage = <String, String>{
        'sync_pending_encryption_identity': jsonEncode({
          'owner': 'user-auth',
          'revision': 'synthetic-revision',
          'generation': 0,
          'salt': base64Encode(salt),
          'ciphertext': 'pending-verifier',
          'nonce': 'pending-nonce',
        }),
      };
      final sut = _buildAuthSut(sharedStorage: storage);
      addTearDown(() => sut.service.dispose());

      final pending = await sut.service.getPendingEncryptionIdentity();
      final error = await sut.service.retryPendingEncryptionIdentity();

      expect(pending, isNotNull);
      expect(pending!.salt, orderedEquals(salt));
      expect(error, isNull);
      expect(storage.containsKey('sync_pending_encryption_identity'), isFalse);
      final profile = await sut.client.readProfile();
      expect(profile!['encryption_salt'], base64Encode(salt));
      expect(profile['verifier_ciphertext'], 'pending-verifier');
      expect(profile['verifier_nonce'], 'pending-nonce');
    });

    for (final (tokenField, token, reason) in [
      ('message', 'SYNC_CLIENT_UPGRADE_REQUIRED', 'client_upgrade'),
      ('hint', 'SYNC_CLIENT_UPGRADE_REQUIRED', 'client_upgrade'),
      ('details', 'SYNC_CLIENT_UPGRADE_REQUIRED', 'client_upgrade'),
      ('hint', 'SYNC_SUBSCRIPTION_REQUIRED', 'entitlement'),
      ('details', 'SYNC_SUBSCRIPTION_REQUIRED', 'entitlement'),
      ('message', 'SYNC_SUBSCRIPTION_REQUIRED', 'entitlement'),
      ('message', 'opaque-private-sql-message', 'unclassified'),
      (
        'message',
        'Sync profile creation requires an active subscription',
        'unclassified',
      ),
      ('both', 'SYNC_CLIENT_UPGRADE_REQUIRED', 'client_upgrade'),
      ('message', 'PREFIX_SYNC_CLIENT_UPGRADE_REQUIRED', 'unclassified'),
    ]) {
      test(
        'identity denial $reason in $tokenField retains exact retry',
        () async {
          final sut = _buildAuthSut();
          addTearDown(() => sut.service.dispose());
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          var allowed = false;
          sut.adapter.beforeRpc = (functionName) {
            if (functionName == 'initialize_own_sync_encryption_v3' &&
                !allowed) {
              throw PostgrestException(
                message: tokenField == 'message' || tokenField == 'both'
                    ? token
                    : 'opaque-private-sql-message',
                code: '42501',
                hint: tokenField == 'both'
                    ? 'SYNC_SUBSCRIPTION_REQUIRED'
                    : tokenField == 'hint'
                    ? token
                    : null,
                details: tokenField == 'details' ? token : null,
              );
            }
          };
          final salt = Uint8List.fromList(List.filled(32, 7));
          await expectLater(
            sut.service.storeEncryptionIdentity(
              salt: salt,
              verifierCiphertext: 'private-verifier',
              verifierNonce: 'private-nonce',
            ),
            throwsA(
              isA<SyncEncryptionIdentityDenied>()
                  .having(
                    (e) => e.errorCode,
                    'errorCode',
                    AppErrorCode.syncCloudPermissionDenied,
                  )
                  .having(
                    (e) => e.fields['denialReason']?.encoded,
                    'denialReason',
                    reason,
                  )
                  .having(
                    (e) => e.feedbackCode,
                    'feedbackCode',
                    reason == 'client_upgrade'
                        ? SyncAuthService.syncServerWriteDeniedErrorCode
                        : SyncAuthService.syncRequiresSubscriptionErrorCode,
                  ),
            ),
          );
          expect(
            lines.where(
              (line) =>
                  line.contains('event=performance.bounded_operation.failed') &&
                  line.contains('operation=identity_commit'),
            ),
            isEmpty,
          );
          final staged = sut.storageBacking['sync_pending_encryption_identity'];
          expect(staged, isNotNull);
          expect(await sut.client.readProfile(), isNull);
          expect(
            sut.storageBacking.containsKey('sync_encryption_salt'),
            isFalse,
          );
          allowed = true;
          expect(await sut.service.retryPendingEncryptionIdentity(), isNull);
          final profile = await sut.client.readProfile();
          expect(profile!['encryption_salt'], base64Encode(salt));
          expect(profile['verifier_ciphertext'], 'private-verifier');
          expect(profile['verifier_nonce'], 'private-nonce');
          expect(
            sut.storageBacking.containsKey('sync_pending_encryption_identity'),
            isFalse,
          );
          for (final secret in [
            'opaque-private-sql-message',
            'private-verifier',
            'private-nonce',
            base64Encode(salt),
          ]) {
            expect(lines.join('\n'), isNot(contains(secret)));
          }
        },
      );
    }

    test(
      'malformed staged identity remains retained and blocks readiness',
      () async {
        final storage = <String, String>{
          'sync_pending_encryption_identity': '{"salt":"invalid"}',
        };
        final sut = _buildAuthSut(sharedStorage: storage);
        addTearDown(() => sut.service.dispose());

        await expectLater(
          sut.service.getPendingEncryptionIdentity(),
          throwsA(isA<StateError>()),
        );
        expect(
          storage['sync_pending_encryption_identity'],
          '{"salt":"invalid"}',
        );
      },
    );

    test('rejects a staged retry unless the complete tuple matches', () async {
      final salt = Uint8List.fromList(
        List<int>.generate(32, (index) => index + 1),
      );
      final storage = <String, String>{
        'sync_pending_encryption_identity': jsonEncode({
          'salt': base64Encode(salt),
          'ciphertext': 'staged-verifier',
          'nonce': 'staged-nonce',
        }),
      };
      final sut = _buildAuthSut(sharedStorage: storage);
      addTearDown(() => sut.service.dispose());

      final error = await sut.service.storeEncryptionIdentity(
        salt: salt,
        verifierCiphertext: 'different-verifier',
        verifierNonce: 'different-nonce',
      );

      expect(error, contains('same passphrase'));
      expect(storage.containsKey('sync_pending_encryption_identity'), isTrue);
      expect(await sut.client.readProfile(), isNull);
    });

    test('profile lookup outage blocks identity setup', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      sut.server
        ..injectFailure(FakeFailure.profileReadUnavailable)
        ..injectFailure(FakeFailure.profileReadUnavailable);

      final error = await sut.service.storeEncryptionIdentity(
        salt: Uint8List.fromList(List<int>.generate(32, (index) => index + 1)),
        verifierCiphertext: 'verifier',
        verifierNonce: 'nonce',
      );

      expect(error, contains('confirmation is pending'));
      expect(sut.storageBacking.containsKey('sync_encryption_salt'), isFalse);
      expect(
        sut.storageBacking.containsKey('sync_pending_encryption_identity'),
        isTrue,
      );
      expect(await sut.client.readProfile(), isNull);
    });

    test('rejects replacing an existing encryption identity', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      final originalSalt = List<int>.generate(32, (i) => i + 1);
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(originalSalt),
        'is_deleted': false,
        'verifier_ciphertext': 'original-verifier',
        'verifier_nonce': 'original-nonce',
      });

      final replacement = Uint8List.fromList(
        List<int>.generate(32, (i) => 255 - i),
      );
      final error = await sut.service.storeEncryptionIdentity(
        salt: replacement,
        verifierCiphertext: 'replacement-verifier',
        verifierNonce: 'replacement-nonce',
      );

      expect(error, contains('cannot be replaced'));
      final profile = await sut.client.readProfile();
      expect(profile!['encryption_salt'], base64Encode(originalSalt));
      expect(profile['verifier_ciphertext'], 'original-verifier');
      expect(profile['verifier_nonce'], 'original-nonce');
      expect(sut.storageBacking.containsKey('sync_encryption_salt'), isFalse);
    });

    test('rejects reactivating a historical deleted blank profile', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': null,
        'is_deleted': true,
      });

      final error = await sut.service.storeEncryptionIdentity(
        salt: Uint8List.fromList(List<int>.generate(16, (i) => i + 1)),
        verifierCiphertext: 'new-verifier',
        verifierNonce: 'new-nonce',
      );

      expect(error, contains('cannot be replaced'));
      final profile = await sut.client.readProfile();
      expect(profile!['encryption_salt'], isNull);
      expect(profile['is_deleted'], isTrue);
    });

    test('rejects replacing the verifier for an active salt', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      final salt = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(salt),
        'is_deleted': false,
        'verifier_ciphertext': 'original-verifier',
        'verifier_nonce': 'original-nonce',
      });

      final error = await sut.service.storeEncryptionIdentity(
        salt: salt,
        verifierCiphertext: 'replacement-verifier',
        verifierNonce: 'replacement-nonce',
      );

      expect(error, contains('cannot be replaced'));
      final profile = await sut.client.readProfile();
      expect(profile!['verifier_ciphertext'], 'original-verifier');
      expect(profile['verifier_nonce'], 'original-nonce');
    });

    test('accepts an exact encryption identity retry', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      final salt = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(salt),
        'is_deleted': false,
        'verifier_ciphertext': 'same-verifier',
        'verifier_nonce': 'same-nonce',
      });

      final error = await sut.service.storeEncryptionIdentity(
        salt: salt,
        verifierCiphertext: 'same-verifier',
        verifierNonce: 'same-nonce',
      );

      expect(error, isNull);
    });

    test('wipe then initialize installs a fresh encryption identity', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(
          List<int>.generate(32, (index) => index + 1),
        ),
        'is_deleted': false,
      });
      final wipe = await sut.service.wipeAllRemoteData(forIdentityReset: true);
      final salt = Uint8List.fromList(List<int>.generate(16, (i) => i + 10));

      final error = await sut.service.storeEncryptionIdentity(
        salt: salt,
        verifierCiphertext: 'new-verifier',
        verifierNonce: 'new-nonce',
      );
      final profile = await sut.client.readProfile();

      expect(wipe.success, isTrue);
      expect(error, isNull);
      expect(profile!['encryption_salt'], base64Encode(salt));
      expect(profile['is_deleted'], isFalse);
      expect(profile['verifier_ciphertext'], 'new-verifier');
      expect(profile['verifier_nonce'], 'new-nonce');
    });

    test(
      'getStoredSalt returns null when profile has DELETED placeholder',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': 'DELETED',
        });
        final salt = await sut.service.getStoredSalt();
        expect(
          salt,
          isNull,
          reason: 'DELETED placeholder must NOT be decoded as a salt',
        );
      },
    );
  });

  group('sweep encryption auth', () {
    test(
      'verifier outage propagates with an empty conversation account',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await _installActiveSyncProfile(sut);
        await sut.service.bootstrapCiphertextSession();
        final capture = SilentErrorLogCapture()..install();
        addTearDown(capture.clear);
        sut.adapter.beforeSelect = (table) {
          if (table == 'user_sync_profiles') {
            throw const SocketException('private-canary');
          }
        };
        await expectLater(
          sut.service.getVerifier(),
          throwsA(isA<SocketException>()),
        );
        expect(await sut.adapter.from('sync_conversations').select(), isEmpty);
        expect(
          capture.lines,
          contains(
            allOf(contains('operation=verifier_read'), contains('errorCode=')),
          ),
        );
        expect(capture.lines.join(), isNot(contains('private-canary')));
      },
    );

    for (final code in ['42703', 'PGRST204', '42501']) {
      test(
        'verifier compatibility only accepts missing schema code=$code',
        () async {
          final sut = _buildAuthSut();
          addTearDown(() => sut.service.dispose());
          await sut.service.bootstrapCiphertextSession();
          final capture = SilentErrorLogCapture()..install();
          addTearDown(capture.clear);
          sut.adapter.beforeSelect = (table) {
            throw PostgrestException(message: 'private-canary', code: code);
          };
          if (code == '42501') {
            await expectLater(
              sut.service.getVerifier(),
              throwsA(isA<PostgrestException>()),
            );
          } else {
            expect(await sut.service.getVerifier(), isNull);
          }
          expect(capture.lines, contains(contains('operation=verifier_read')));
        },
      );
    }

    for (final operation in [
      'verifier_read',
      'generation_identity_read',
      'identity_reconciliation',
      'verifier_write',
      'verifier_confirmation',
    ]) {
      test(
        'bounds stalled $operation and preserves identity',
        () async {
          final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
          addTearDown(() => sut.service.dispose());
          await _installActiveSyncProfile(sut);
          await sut.service.bootstrapCiphertextSession();
          final capture = SilentErrorLogCapture()..install();
          addTearDown(capture.clear);
          if (operation == 'identity_reconciliation') {
            sut.adapter.beforeRpc = (name) {
              if (name == 'initialize_own_sync_encryption_v3') {
                throw const SocketException('private-canary');
              }
            };
          }
          if (operation == 'verifier_write') {
            sut.adapter.beforeUpdate = (table) => _neverCompletes<void>();
          } else {
            sut.adapter.beforeSelect = (table) {
              if (table == 'user_sync_profiles') return _neverCompletes<void>();
            };
          }
          if (operation == 'identity_reconciliation') {
            final pending = sut.service.storeEncryptionIdentity(
              salt: Uint8List.fromList(List.filled(32, 3)),
              verifierCiphertext: 'staged',
              verifierNonce: 'nonce',
            );
            expect(await pending, contains('confirmation is pending'));
            expect(
              sut.storageBacking.containsKey(
                'sync_pending_encryption_identity',
              ),
              isTrue,
            );
            expect(
              sut.storageBacking.containsKey('sync_reset_generation'),
              isFalse,
            );
          } else {
            final pending = operation == 'verifier_read'
                ? sut.service.getVerifier()
                : operation == 'generation_identity_read'
                ? sut.service.readGenerationReauthenticationIdentity()
                : sut.service.storeVerifier(
                    ciphertext: 'staged',
                    nonce: 'nonce',
                  );
            await expectLater(pending, throwsA(isA<BoundedRemoteTimeout>()));
          }
          expect(
            capture.lines,
            contains(
              allOf(
                contains('operation=$operation'),
                contains('timedOut=true'),
                contains('errorCode='),
              ),
            ),
          );
        },
        timeout: const Timeout(Duration(seconds: 2)),
      );
    }

    test(
      'bounds a lost setup response and retries the same staged tuple',
      () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(() => sut.service.dispose());
        final capture = SilentErrorLogCapture()..install();
        addTearDown(capture.clear);
        final release = Completer<void>();
        sut.adapter.beforeRpc = (name) {
          if (name == 'initialize_own_sync_encryption_v3') {
            return release.future;
          }
        };
        final salt = Uint8List.fromList(List.filled(32, 3));
        final error = await sut.service.storeEncryptionIdentity(
          salt: salt,
          verifierCiphertext: 'staged',
          verifierNonce: 'nonce',
        );
        expect(error, contains('confirmation is pending'));
        final staged = sut.storageBacking['sync_pending_encryption_identity'];
        expect(staged, isNotNull);
        expect(sut.storageBacking.containsKey('sync_encryption_salt'), isFalse);
        expect(
          await sut.service.storeEncryptionIdentity(
            salt: salt,
            verifierCiphertext: 'different',
            verifierNonce: 'nonce',
          ),
          contains('same passphrase'),
        );
        expect(sut.storageBacking['sync_pending_encryption_identity'], staged);
        release.complete();
        await Future<void>.delayed(Duration.zero);
        sut.adapter.beforeRpc = null;
        expect(await sut.service.retryPendingEncryptionIdentity(), isNull);
        expect(
          (await sut.client.readProfile())!['verifier_ciphertext'],
          'staged',
        );
        expect(
          sut.storageBacking.containsKey('sync_pending_encryption_identity'),
          isFalse,
        );
        expect(
          capture.lines,
          contains(
            allOf(
              contains('operation=identity_commit'),
              contains('event=sync.push.timed_out'),
              contains('timedOut=true'),
            ),
          ),
        );
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );
  });

  group('Verifier round-trip', () {
    test('storeVerifier then getVerifier returns the stored tuple', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      // Seed the profile with a salt so subsequent reads have a row.
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'OK',
      });

      await sut.service.storeVerifier(
        ciphertext: 'cipher-text',
        nonce: 'nonce-text',
      );
      final v = await sut.service.getVerifier();
      expect(v, isNotNull);
      expect(v!.ciphertext, 'cipher-text');
      expect(v.nonce, 'nonce-text');
    });

    test('storeVerifier cannot replace an existing verifier', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': 'OK',
        'verifier_ciphertext': 'original-verifier',
        'verifier_nonce': 'original-nonce',
      });

      final error = await sut.service.storeVerifier(
        ciphertext: 'replacement-verifier',
        nonce: 'replacement-nonce',
      );

      expect(error, contains('cannot be replaced'));
      final verifier = await sut.service.getVerifier();
      expect(verifier!.ciphertext, 'original-verifier');
      expect(verifier.nonce, 'original-nonce');
    });

    test('getVerifier returns null when the row is missing', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      expect(await sut.service.getVerifier(), isNull);
    });

    test('storeVerifier fails when no durable profile row exists', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final error = await sut.service.storeVerifier(
        ciphertext: 'cipher-text',
        nonce: 'nonce-text',
      );

      expect(error, contains('encryption profile is missing'));
      expect(await sut.client.readProfile(), isNull);
    });
  });

  group('Static error classifiers', () {
    test('isUnrecoverableAuthError detects refresh_token_not_found via '
        'string fallback', () async {
      expect(
        SyncAuthService.isUnrecoverableAuthError(
          Exception('AuthApiException: refresh_token_not_found'),
        ),
        isTrue,
      );
      expect(
        SyncAuthService.isUnrecoverableAuthError(
          Exception('something else entirely'),
        ),
        isFalse,
      );
    });

    test(
      'isUnrecoverableAuthError detects already-used refresh tokens',
      () async {
        expect(
          SyncAuthService.isUnrecoverableAuthError(
            Exception(
              'AuthApiException(message: Invalid Refresh Token: Already Used, '
              'statusCode: 400, code: refresh_token_already_used)',
            ),
          ),
          isTrue,
        );
      },
    );

    test(
      'isTransientAuthNetworkError detects fetch-retry network errors',
      () async {
        expect(
          SyncAuthService.isTransientAuthNetworkError(
            Exception(
              'AuthRetryableFetchException: SocketException: '
              'Failed host lookup',
            ),
          ),
          isTrue,
        );
        expect(
          SyncAuthService.isTransientAuthNetworkError(
            Exception('not a network error'),
          ),
          isFalse,
        );
      },
    );
  });

  group('markReady', () {
    test('emits SyncAuthState.ready on the stream', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final emissions = <SyncAuthState>[];
      final sub = sut.service.authStateStream.listen(emissions.add);
      sut.service.markReady();
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(emissions, contains(SyncAuthState.ready));
      expect(sut.service.currentState, SyncAuthState.ready);
      await sub.cancel();
    });
  });

  group('sendPasswordResetEmail', () {
    test('confirmed reset uses the allow-listed HTTPS redirect', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      when(
        () => sut.adapter.auth.resetPasswordForEmail(
          'x@y.com',
          redirectTo: 'https://unboundchat.net/auth-callback/',
        ),
      ).thenAnswer((_) async {});
      final ok = await sut.service.sendPasswordResetEmail('x@y.com');
      expect(ok, isTrue);
      verify(
        () => sut.adapter.auth.resetPasswordForEmail(
          'x@y.com',
          redirectTo: 'https://unboundchat.net/auth-callback/',
        ),
      ).called(1);
    });
  });

  group('wipeAllRemoteData', () {
    for (final entry in [
      (
        sql: 'P0001',
        message: 'Stale sync reset generation',
        code: AppErrorCode.syncAuthSessionRejected,
      ),
      (
        sql: 'P0001',
        message: 'A sync encryption reset is already pending',
        code: AppErrorCode.syncAuthCleanupPending,
      ),
      (
        sql: 'P0001',
        message: 'Reset capability does not match the pending wipe',
        code: AppErrorCode.syncAuthStateInvalid,
      ),
      (
        sql: 'P0001',
        message: 'No matching reset is pending',
        code: AppErrorCode.syncAuthStateInvalid,
      ),
      (
        sql: 'PGRST301',
        message: 'PRIVATE_CANARY',
        code: AppErrorCode.syncAuthSessionRejected,
      ),
      // A busy owner applied nothing; the wipe is retryable, not a profile.
      (
        sql: '55P03',
        message: 'sync_owner_busy',
        code: AppErrorCode.syncAuthServiceUnavailable,
      ),
    ]) {
      test('wipe refusal ${entry.message} retains evidence and rows', () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        sut.adapter.beforeRpc = (name) {
          if (name == 'wipe_own_sync_data') {
            throw PostgrestException(code: entry.sql, message: entry.message);
          }
        };
        final result = await sut.service.wipeAllRemoteData();
        expect(result.success, isFalse);
        expect(result.errorCode, entry.code);
        expect((await sut.client.readProfile())!['is_deleted'], isFalse);
        expect(
          logs.where((line) => line.contains('event=sync.remote_wipe.failed')),
          hasLength(1),
        );
        expect(logs.join(), contains('errorCode=${entry.code}'));
        expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
      });
    }
    for (final error in [
      TimeoutException('PRIVATE_CANARY'),
      const SocketException('PRIVATE_CANARY'),
    ]) {
      test('wipe ${error.runtimeType} preserves uncertainty', () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        sut.adapter.beforeRpc = (name) {
          if (name == 'wipe_own_sync_data') throw error;
        };
        final result = await sut.service.wipeAllRemoteData();
        expect(result.success, isFalse);
        expect(result.outcomeUnknown, isTrue);
        expect(
          logs.join(),
          contains(
            error is TimeoutException
                ? 'event=sync.remote_wipe.timed_out'
                : 'event=sync.remote_wipe.failed',
          ),
        );
        expect(logs.join(), isNot(contains('PRIVATE_CANARY')));
      });
    }

    test(
      'stale wipe reports one failure with formatted stack frames',
      () async {
        final sut = _buildAuthSut();
        addTearDown(sut.service.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var wipeDispatched = false;
        sut.adapter.beforeRpc = (name) {
          if (name == 'wipe_own_sync_data') wipeDispatched = true;
        };

        final wipe = sut.service.wipeAllRemoteData();
        // The wipe has captured its authority and awaits the pending-wipe read.
        sut.client.expireSession();
        final result = await wipe;

        expect(wipeDispatched, isFalse);
        expect(result.success, isFalse);
        expect(result.errorCode, AppErrorCode.syncAuthCancelled);
        final failures = logs
            .where((line) => line.contains('event=sync.remote_wipe.failed'))
            .toList();
        expect(failures, hasLength(1));
        final parts = failures.single.split('\n  Stack: ');
        expect(parts, hasLength(2));
        expect(parts.first, contains(' ERROR   [SYNC] '));
        expect(
          parts.first,
          contains('errorCode=${AppErrorCode.syncAuthCancelled}'),
        );
        expect(failures.single, isNot(contains('\n  Error')));
        expect(failures.single, isNot(contains('PRIVATE_CANARY')));

        final frames = parts.last.split('\n');
        expect(frames.first, contains('_AuthSessionEvidence.requireCurrent'));
        expect(frames[1], contains('RemoteDataWiper.wipeAllRemoteData'));
        final frameFormat = RegExp(
          r'^(?:#\d+ +\S.* \([^()]+:\d+:\d+\)|<asynchronous suspension>)$',
        );
        for (final (index, frame) in frames.indexed) {
          if (index > 0) expect(frame, startsWith('         '));
          expect(frame.trim(), matches(frameFormat));
        }
      },
    );

    test(
      'wipe session getter failure reports one failure with formatted stack frames',
      () async {
        var failSessionRead = false;
        final sut = _buildAuthSut(
          wrapAuthClient: (client) {
            final auth = _MockGoTrueClient();
            when(() => auth.currentUser).thenAnswer((_) => client.currentUser);
            when(() => auth.currentSession).thenAnswer((_) {
              if (failSessionRead) throw StateError('session read failed');
              return client.currentSession;
            });
            when(
              () => auth.onAuthStateChange,
            ).thenAnswer((_) => client.onAuthStateChange);
            return auth;
          },
        );
        addTearDown(sut.service.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(() => sut.storage.read('sync_pending_remote_wipe')).thenAnswer((
          _,
        ) async {
          failSessionRead = true;
          return null;
        });
        var wipeDispatched = false;
        sut.adapter.beforeRpc = (name) {
          if (name == 'wipe_own_sync_data') wipeDispatched = true;
        };
        final result = await sut.service.wipeAllRemoteData();
        const code = AppErrorCode.syncAuthStateInvalid;
        expect(wipeDispatched, isFalse);
        expect(result.success, isFalse);
        final failures = logs.where(
          (line) => line.contains('event=sync.remote_wipe.failed'),
        );
        expect(failures, hasLength(1));
        final parts = failures.single.split('\n  Stack: ');
        expect(parts, hasLength(2));
        expect(parts.first, contains(' ERROR   [SYNC] '));
        expect(parts.first, contains('errorCode=$code'));
        expect(failures.single, isNot(contains('\n  Error')));
        final frames = parts.last.split('\n');
        final firstAppFrame = frames.firstWhere(
          (frame) => frame.contains('package:unboundchat/'),
        );
        expect(firstAppFrame, contains('_AuthSessionEvidence.isCurrent'));
        final frameFormat = RegExp(
          r'^(?:#\d+ +\S.* \([^()]+:\d+:\d+\)|<asynchronous suspension>)$',
        );
        for (final (index, frame) in frames.indexed) {
          if (index > 0) expect(frame, startsWith('         '));
          expect(frame.trim(), matches(frameFormat));
        }
      },
    );

    test('session evidence stream getter failure keeps master frames', () {
      var captureStarted = false;
      final getterFailure = StateError('auth stream getter failed');
      final sut = _buildAuthSut(
        wrapAuthClient: (client) {
          final auth = _MockGoTrueClient();
          when(() => auth.currentUser).thenAnswer((_) => client.currentUser);
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => client.currentSession);
          when(() => auth.onAuthStateChange).thenAnswer((_) {
            if (captureStarted) throw getterFailure;
            return client.onAuthStateChange;
          });
          return auth;
        },
      );
      addTearDown(sut.service.dispose);
      captureStarted = true;

      StackTrace? propagatedStack;
      try {
        sut.service.captureAccountOperationAuthority();
      } on StateError catch (error, stackTrace) {
        expect(error, same(getterFailure));
        propagatedStack = stackTrace;
      }
      expect(propagatedStack, isNotNull);
      final frames = propagatedStack.toString().trimRight().split('\n');
      expect(
        frames.where((frame) => frame.contains('package:unboundchat/')),
        hasLength(2),
      );
      expect(frames.first, matches(r'^#0 +\S.* \([^()]+:\d+:\d+\)$'));
    });

    test('bounded auth sample failure keeps master frames', () async {
      var revocationAttempted = false;
      final getterFailure = StateError('auth sample getter failed');
      final sut = _buildAuthSut(
        wrapAuthClient: (client) {
          final admin = client.admin;
          when(
            () => admin.signOut(any(), scope: SignOutScope.global),
          ).thenAnswer((_) async {
            revocationAttempted = true;
            throw StateError('global revocation failed');
          });
          final auth = _MockGoTrueClient();
          when(() => auth.admin).thenReturn(admin);
          when(() => auth.currentUser).thenAnswer((_) {
            if (revocationAttempted) throw getterFailure;
            return client.currentUser;
          });
          when(
            () => auth.currentSession,
          ).thenAnswer((_) => client.currentSession);
          when(
            () => auth.onAuthStateChange,
          ).thenAnswer((_) => client.onAuthStateChange);
          return auth;
        },
      );
      addTearDown(sut.service.dispose);

      StackTrace? propagatedStack;
      try {
        await sut.service.signOutAllDevices();
      } on StateError catch (error, stackTrace) {
        expect(error, same(getterFailure));
        propagatedStack = stackTrace;
      }
      expect(revocationAttempted, isTrue);
      expect(propagatedStack, isNotNull);
      final frames = propagatedStack.toString().trimRight().split('\n');
      expect(
        frames.where((frame) => frame.contains('package:unboundchat/')),
        hasLength(6),
      );
      expect(frames.first, matches(r'^#0 +\S.* \([^()]+:\d+:\d+\)$'));
    });

    test(
      'pending issued blob obligations cannot be reported as wiped',
      () async {
        final blobs = _RetryableBlobStore()..pendingCleanup = 1;
        final sut = _buildAuthSut(blobStore: blobs, legacyBlobStore: blobs);
        addTearDown(sut.service.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await _installActiveSyncProfile(sut);
        final result = await sut.service.wipeAllRemoteData();
        expect(result.success, isFalse);
        expect(sut.storageBacking['sync_pending_remote_wipe'], isNotNull);
        expect(logs.join(), contains('errorCode=sync_auth_cleanup_pending'));
        expect(logs.join(), isNot(contains('event=sync.remote_wipe.ok')));
        blobs.pendingCleanup = 0;
        expect((await sut.service.wipeAllRemoteData()).success, isTrue);
      },
    );

    test('SQL refusal retains its categorical failure identity', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      sut.adapter.beforeRpc = (name) {
        if (name == 'wipe_own_sync_data') {
          throw const PostgrestException(
            code: '42501',
            message: 'PRIVATE_SQL_CANARY',
          );
        }
      };
      final result = await sut.service.wipeAllRemoteData();
      expect(result.success, isFalse);
      expect(
        logs.join(),
        contains('errorCode=sync_auth_profile_permission_denied'),
      );
      expect(logs.join(), isNot(contains('unknown_sync')));
      expect(logs.join(), isNot(contains('PRIVATE_SQL_CANARY')));
    });

    test('tracked cleanup refuses a different authenticated account', () async {
      final sut = _buildAuthSut();
      addTearDown(sut.service.dispose);
      final tracker = RemoteCleanupTracker.forTesting('another-account');
      await _installActiveSyncProfile(sut);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      final summary = await tracker.flush(auth: sut.service);

      expect(summary['succeeded'], isFalse);
      expect(
        (await sut.client.readProfile())!['encryption_salt'],
        'active-salt',
      );
      expect(logs.join('\n'), contains('event=sync.remote_wipe.failed'));
    });

    for (final restoreOriginal in [false, true]) {
      test('wipe refuses session changes during pending-state read '
          '(restore=$restoreOriginal)', () async {
        final states = StreamController<AuthState>.broadcast(sync: true);
        Session? session;
        final sut = _buildAuthSut(
          wrapAuthClient: (delegate) {
            session = delegate.currentSession;
            final auth = _MockGoTrueClient();
            when(() => auth.currentUser).thenAnswer((_) => session?.user);
            when(() => auth.currentSession).thenAnswer((_) => session);
            when(() => auth.onAuthStateChange).thenAnswer((_) => states.stream);
            return auth;
          },
        );
        addTearDown(states.close);
        addTearDown(sut.service.dispose);
        await _installActiveSyncProfile(sut);
        final original = session!;
        var wipeCalls = 0;
        sut.adapter.beforeRpc = (name) {
          if (name == 'wipe_own_sync_data') wipeCalls++;
        };
        when(() => sut.storage.read('sync_pending_remote_wipe')).thenAnswer((
          _,
        ) async {
          session = Session(
            accessToken: 'synthetic-replacement',
            tokenType: 'bearer',
            user: original.user,
          );
          states.add(AuthState(AuthChangeEvent.signedIn, session));
          if (restoreOriginal) {
            session = original;
            states.add(AuthState(AuthChangeEvent.signedIn, session));
          }
          return null;
        });
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final result = await sut.service.wipeAllRemoteData(
          expectedUserId: 'user-auth',
        );

        expect(result.success, isFalse);
        expect(wipeCalls, 0);
        expect(
          (await sut.client.readProfile())!['encryption_salt'],
          'active-salt',
        );
        expect(logs.join('\n'), contains('event=sync.remote_wipe.failed'));
      });
    }

    for (final stage in ['rpc', 'blob_list']) {
      test(
        'wipe stops follow-on cleanup after session changes at $stage',
        () async {
          Session? replacement;
          final blobs = _RetryableBlobStore();
          final sut = _buildAuthSut(
            sharedStorage: {'sync_enabled': 'true'},
            blobStore: blobs,
            wrapAuthClient: (delegate) {
              final auth = _MockGoTrueClient();
              when(
                () => auth.currentUser,
              ).thenAnswer((_) => delegate.currentUser);
              when(
                () => auth.currentSession,
              ).thenAnswer((_) => replacement ?? delegate.currentSession);
              when(
                () => auth.onAuthStateChange,
              ).thenAnswer((_) => delegate.onAuthStateChange);
              return auth;
            },
          );
          addTearDown(sut.service.dispose);
          await _installActiveSyncProfile(sut);
          blobs.objects['user-auth/attachment'] = Uint8List.fromList([1]);
          void changeSession() {
            replacement = Session(
              accessToken: 'synthetic-replacement',
              tokenType: 'bearer',
              user: sut.service.currentUser!,
            );
          }

          if (stage == 'rpc') {
            sut.adapter.afterRpc = (name) {
              if (name == 'wipe_own_sync_data') changeSession();
            };
          } else {
            blobs.beforeList = changeSession;
          }
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final result = await sut.service.wipeAllRemoteData(
            expectedUserId: 'user-auth',
          );

          expect(result.success, isFalse);
          expect(blobs.deleteAttempts, 0);
          expect(sut.storageBacking['sync_enabled'], 'true');
          expect(
            logs.join('\n'),
            contains(
              stage == 'rpc'
                  ? 'event=sync.remote_wipe.failed'
                  : 'event=sync.remote_blob_cleanup.degraded',
            ),
          );
          expect(logs.join('\n'), contains('errorCode=sync_auth_cancelled'));
        },
      );
    }

    test('returns a WipeRemoteResult with deletion counts', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(List<int>.generate(32, (i) => i)),
        'is_deleted': false,
      });

      // Seed two convs + one message so the wipe has something to
      // delete (via the cascade-style updates).
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          EncryptedRow(syncId: 'cw-1', encryptedContent: 'x', nonce: 'x'),
          EncryptedRow(syncId: 'cw-2', encryptedContent: 'x', nonce: 'x'),
        ],
      );

      final result = await sut.service.wipeAllRemoteData();
      expect(result.success, isTrue);
      final profile = await sut.client.readProfile();
      expect(profile, isNotNull);
      expect(profile!['encryption_salt'], 'DELETED');
      expect(profile['is_deleted'], isTrue);
      expect(profile['sync_version'], 0);
    });

    test('a stale writer cannot reintroduce rows after the wipe', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      final staleClient = sut.server.newClient(userId: 'user-auth');
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(
          List<int>.generate(32, (index) => index),
        ),
        'is_deleted': false,
      });

      final result = await sut.service.wipeAllRemoteData();

      expect(result.success, isTrue);
      await expectLater(
        staleClient.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: 'stale-conversation',
              encryptedContent: 'old-ciphertext',
              nonce: 'old-nonce',
            ),
          ],
        ),
        throwsA(
          isA<FakePostgrestException>().having(
            (error) => error.code,
            'code',
            '42501',
          ),
        ),
      );
      expect(
        sut.server.rowCount(
          userId: 'user-auth',
          type: SyncEntityType.conversation,
        ),
        0,
      );
    });

    test(
      'transactional failure preserves all remote rows and profile',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': base64Encode(List<int>.generate(32, (i) => i)),
          'is_deleted': false,
        });
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: 'preserved-conversation',
              encryptedContent: 'ciphertext',
              nonce: 'nonce',
            ),
          ],
        );
        sut.server.injectFailure(FakeFailure.remoteWipeUnavailable);

        final result = await sut.service.wipeAllRemoteData();
        final remaining = await sut.client.pull(
          type: SyncEntityType.conversation,
        );
        final profile = await sut.client.readProfile();

        expect(result.success, isFalse);
        expect(
          remaining.rows.map((row) => row.syncId),
          contains('preserved-conversation'),
        );
        expect(profile!['is_deleted'], isFalse);
        expect(profile['encryption_salt'], isNot('DELETED'));
      },
    );
    test(
      'only the wipe initiator reinitializes and old device stays stale',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': base64Encode(List<int>.filled(32, 1)),
          'is_deleted': false,
        });
        final staleClient = sut.server.newClient(userId: 'user-auth');

        expect((await sut.service.wipeAllRemoteData()).success, isTrue);
        final otherDevice = _buildAuthSut(syncServer: sut.server);
        addTearDown(() => otherDevice.service.dispose());
        final nextSalt = Uint8List.fromList(List<int>.filled(32, 2));

        final otherError = await otherDevice.service.storeEncryptionIdentity(
          salt: nextSalt,
          verifierCiphertext: 'other-verifier',
          verifierNonce: 'other-nonce',
        );
        expect(otherError, isNotNull);

        final initiatorError = await sut.service.storeEncryptionIdentity(
          salt: nextSalt,
          verifierCiphertext: 'initiator-verifier',
          verifierNonce: 'initiator-nonce',
        );
        expect(initiatorError, isNull);
        expect(await sut.service.getStoredResetGeneration(), 1);
        await expectLater(
          staleClient.push(
            type: SyncEntityType.conversation,
            batch: [
              EncryptedRow(
                syncId: 'retired-key-row',
                encryptedContent: 'retired-ciphertext',
                nonce: 'retired-nonce',
              ),
            ],
          ),
          throwsA(isA<FakePostgrestException>()),
        );
      },
    );

    test('wrong reset nonce cannot consume another wipe capability', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await sut.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(List<int>.filled(32, 3)),
        'is_deleted': false,
      });
      expect((await sut.service.wipeAllRemoteData()).success, isTrue);

      await expectLater(
        sut.adapter.rpc<void>(
          'initialize_own_sync_encryption_v3',
          params: {
            'p_expected_owner': sut.client.userId,
            'p_expected_generation': 1,
            'p_encryption_salt': base64Encode(List<int>.filled(32, 4)),
            'p_verifier_ciphertext': 'wrong-verifier',
            'p_verifier_nonce': 'wrong-nonce',
            'p_reset_nonce': base64Encode(List<int>.filled(32, 9)),
            'p_reset_generation': 1,
          },
        ),
        throwsA(isA<StateError>()),
      );
      expect(sut.client.isEncryptionResetPending, isTrue);
      expect((await sut.client.readProfile())!['encryption_salt'], 'DELETED');
    });

    test('blob cleanup capability survives restart and retries', () async {
      final server = FakeSyncServer.entitled();
      final storage = <String, String>{};
      final blobs = _RetryableBlobStore(failDeletes: true)
        ..objects['user-auth/blob-a'] = Uint8List.fromList([1, 2, 3]);
      final first = _buildAuthSut(
        syncServer: server,
        sharedStorage: storage,
        blobStore: blobs,
        legacyBlobStore: blobs,
      );
      await first.client.writeProfile({
        'id': 'user-auth',
        'encryption_salt': base64Encode(List<int>.filled(32, 5)),
        'is_deleted': false,
      });

      final interrupted = await first.service.wipeAllRemoteData();
      expect(interrupted.success, isFalse);
      expect(storage['sync_pending_remote_wipe'], isNotNull);
      expect(await first.service.ensureCurrentResetGeneration(), isFalse);
      expect(first.service.currentUser, isNotNull);
      await first.service.dispose();

      blobs.failDeletes = false;
      final restarted = _buildAuthSut(
        syncServer: server,
        sharedStorage: storage,
        blobStore: blobs,
        legacyBlobStore: blobs,
      );
      addTearDown(() => restarted.service.dispose());
      final retried = await restarted.service.wipeAllRemoteData();

      expect(retried.success, isTrue);
      expect(blobs.objects, isEmpty);
      final pending = jsonDecode(storage['sync_pending_remote_wipe']!);
      expect(pending['blob_cleanup_pending'], isFalse);
      expect(blobs.deleteAttempts, greaterThanOrEqualTo(2));
    });

    test(
      'released direct tombstone atomically wipes but cannot reset',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': base64Encode(List<int>.filled(32, 6)),
          'is_deleted': false,
        });
        await sut.client.push(
          type: SyncEntityType.conversation,
          batch: [
            EncryptedRow(
              syncId: 'legacy-row',
              encryptedContent: 'ciphertext',
              nonce: 'nonce',
            ),
          ],
        );

        await sut.adapter.from('user_sync_profiles').upsert({
          'id': 'user-auth',
          'encryption_salt': 'DELETED',
          'is_deleted': true,
          'sync_version': 0,
        });

        expect(
          sut.server.rowCount(
            userId: 'user-auth',
            type: SyncEntityType.conversation,
          ),
          0,
        );
        expect(sut.client.isEncryptionResetPending, isTrue);
        final resetError = await sut.service.storeEncryptionIdentity(
          salt: Uint8List.fromList(List<int>.filled(32, 7)),
          verifierCiphertext: 'legacy-reset-verifier',
          verifierNonce: 'legacy-reset-nonce',
        );
        expect(resetError, isNotNull);
      },
    );

    test(
      'offline generation probe fails closed before remote readiness',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': base64Encode(List<int>.filled(32, 8)),
          'is_deleted': false,
        });
        sut.server.injectFailure(FakeFailure.profileReadUnavailable);

        await expectLater(
          sut.service.ensureCurrentResetGeneration(),
          throwsA(
            isA<SyncReasonException>().having(
              (error) => error.reason,
              'reason',
              SyncStatusReason.accountValidityCheckFailed,
            ),
          ),
        );
      },
    );
  });

  group('signUpWithEmail', () {
    test('starts profile and reset guard reads together', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      final profileStarted = Completer<void>();
      final guardStarted = Completer<void>();
      final release = Completer<void>();
      sut.adapter.beforeSelect = (table) async {
        if (table != 'user_sync_profiles') return;
        profileStarted.complete();
        await release.future;
      };
      sut.adapter.beforeRpc = (name) async {
        if (name != 'is_own_sync_encryption_reset_pending') return;
        guardStarted.complete();
        await release.future;
      };

      final signup = sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await profileStarted.future;
      expect(guardStarted.isCompleted, isTrue);
      release.complete();
      expect((await signup).isNewUser, isTrue);
    });

    test('ignores a failed reset guard when a profile exists', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);
      var guardCalls = 0;
      sut.adapter.beforeRpc = (name) {
        if (name == 'is_own_sync_encryption_reset_pending') {
          guardCalls++;
          throw StateError('reset guard unavailable');
        }
      };

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );
      expect(result.success, isTrue);
      expect(result.isNewUser, isFalse);
      expect(guardCalls, 1);
    });

    test('uses reset guard failure when the profile is missing', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      sut.adapter.beforeRpc = (name) {
        if (name == 'is_own_sync_encryption_reset_pending') {
          throw StateError('reset guard unavailable');
        }
      };

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );
      expect(result.success, isFalse);
      expect(result.isNewUser, isFalse);
      expect(result.error, contains('sync profile unavailable'));
      expect(sut.service.currentUser, isNull);
      expect(sut.service.currentState, SyncAuthState.unauthenticated);
    });

    test('on success returns isNewUser=true and emits authenticated', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final emissions = <SyncAuthState>[];
      final sub = sut.service.authStateStream.listen(emissions.add);

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );

      await Future<void>.delayed(Duration.zero);
      expect(result.success, isTrue);
      expect(result.isNewUser, isTrue);
      expect(
        emissions,
        containsAllInOrder([
          SyncAuthState.loading,
          SyncAuthState.authenticated,
        ]),
      );
      await sub.cancel();
    });
    test('signs in from the signup session without a second call', () async {
      late _ScriptedSignUpGoTrueClient authClient;
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) {
          authClient = _ScriptedSignUpGoTrueClient(delegate);
          return authClient;
        },
      );
      addTearDown(() => sut.service.dispose());

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );

      expect(result.success, isTrue);
      expect(result.confirmation, SyncSignUpConfirmation.none);
      expect(
        authClient.signInWithPasswordCalls,
        0,
        reason:
            'A session came back from signUp; re-authenticating with the '
            'password is exactly the dashboard-dependent bypass we removed',
      );
    });

    test('session-less signup with identities needs confirmation', () async {
      late _ScriptedSignUpGoTrueClient authClient;
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) {
          authClient = _ScriptedSignUpGoTrueClient(
            delegate,
            signUpResponse: AuthResponse(
              user: _UnconfirmedUser(
                identitiesValue: <UserIdentity>[_FakeUserIdentity()],
              ),
            ),
          );
          return authClient;
        },
      );
      addTearDown(() => sut.service.dispose());

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );

      expect(result.success, isFalse);
      expect(result.confirmation, SyncSignUpConfirmation.confirmationRequired);
      expect(result.errorCode, AppErrorCode.authEmailConfirmationRequired);
      expect(result.pendingConfirmationEmail, 'newbie@test.com');
      expect(
        authClient.signInWithPasswordCalls,
        0,
        reason: 'A password sign-in here can only earn email_not_confirmed',
      );
      expect(sut.service.currentState, SyncAuthState.unauthenticated);
    });

    test('empty identities stays ambiguous about the account', () async {
      late _ScriptedSignUpGoTrueClient authClient;
      final sut = _buildAuthSut(
        wrapAuthClient: (delegate) {
          authClient = _ScriptedSignUpGoTrueClient(
            delegate,
            signUpResponse: AuthResponse(
              user: _UnconfirmedUser(identitiesValue: const []),
            ),
          );
          return authClient;
        },
      );
      addTearDown(() => sut.service.dispose());

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );

      expect(result.success, isFalse);
      expect(
        result.confirmation,
        SyncSignUpConfirmation.ambiguousExistingAccount,
      );
      expect(result.errorCode, AppErrorCode.authEmailConfirmationRequired);
      expect(result.pendingConfirmationEmail, 'newbie@test.com');
      expect(authClient.signInWithPasswordCalls, 0);
      expect(sut.service.currentState, SyncAuthState.unauthenticated);
    });

    test('fails closed when the new profile cannot be verified', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      sut.server.injectFailure(FakeFailure.profileReadUnavailable);

      final result = await sut.service.signUpWithEmail(
        email: 'newbie@test.com',
        password: 'pw',
      );

      expect(result.success, isFalse);
      expect(result.isNewUser, isFalse);
      expect(result.error, contains('sync profile unavailable'));
      expect(sut.service.isAuthenticated, isFalse);
      expect(sut.service.currentUser, isNull);
      expect(sut.service.currentState, SyncAuthState.unauthenticated);
    });
  });

  group('signOut', () {
    test(
      'U27 sign-out after only gateway revoke never discovers topology',
      () async {
        var drained = false;
        final departure = HermesPushRegistrationDeparture(
          stopAndDrainLiveSession: () async => drained = true,
        );
        final shared = <String, String>{'sync_enabled': 'true'};
        final sut = _buildAuthSut(
          sharedStorage: shared,
          prepareAuthDeparture: (_) => departure.prepare(),
        );
        addTearDown(sut.service.dispose);
        await sut.service.signOut();
        expect(drained, isTrue);
        expect(departure.isFenced, isTrue);
        expect(sut.service.currentUser, isNull);
        expect(shared.containsKey('sync_enabled'), isFalse);
      },
    );

    test(
      'clears local sync-enabled flag and emits unauthenticated state',
      () async {
        final shared = <String, String>{'sync_enabled': 'true'};
        final sut = _buildAuthSut(sharedStorage: shared);

        final emissions = <SyncAuthState>[];
        final sub = sut.service.authStateStream.listen(emissions.add);

        await sut.service.signOut();
        for (var i = 0; i < 3; i++) {
          await Future<void>.delayed(Duration.zero);
        }

        // _clearLocalSyncData removes sync_enabled.
        expect(shared.containsKey('sync_enabled'), isFalse);
        expect(emissions, contains(SyncAuthState.unauthenticated));
        await sub.cancel();
        await sut.service.dispose();
      },
    );

    test(
      'waits for departure while old auth and local sync data remain',
      () async {
        final shared = <String, String>{'sync_enabled': 'true'};
        final guardStarted = Completer<void>();
        final allowGuard = Completer<void>();
        final identitySwitches = <String?>[];
        final sut = _buildAuthSut(
          sharedStorage: shared,
          prepareAuthDeparture: (_) async {
            guardStarted.complete();
            await allowGuard.future;
          },
          switchLocalDataIdentity: (userId) async {
            identitySwitches.add(userId);
            return true;
          },
        );
        addTearDown(() => sut.service.dispose());

        final signOut = sut.service.signOut();
        await guardStarted.future;

        expect(sut.service.currentUser, isNotNull);
        expect(sut.client.isAuthenticated, isTrue);
        expect(shared['sync_enabled'], 'true');
        expect(identitySwitches, isEmpty);

        allowGuard.complete();
        await signOut;
        expect(sut.service.currentUser, isNull);
        expect(shared.containsKey('sync_enabled'), isFalse);
        expect(identitySwitches, [null]);
      },
    );

    test(
      'departure failure leaves old auth and local sync data intact',
      () async {
        final shared = <String, String>{'sync_enabled': 'true'};
        final identitySwitches = <String?>[];
        final sut = _buildAuthSut(
          sharedStorage: shared,
          prepareAuthDeparture: (_) async {
            throw StateError('relay delete failed');
          },
          switchLocalDataIdentity: (userId) async {
            identitySwitches.add(userId);
            return true;
          },
        );
        addTearDown(() => sut.service.dispose());

        await expectLater(sut.service.signOut(), throwsStateError);

        expect(sut.service.currentUser, isNotNull);
        expect(sut.client.isAuthenticated, isTrue);
        expect(shared['sync_enabled'], 'true');
        expect(identitySwitches, isEmpty);
      },
    );

    test('account replacement waits before provider auth starts', () async {
      final events = <String>[];
      final sut = _buildAuthSut(
        authBoundaryEvents: events,
        prepareAuthDeparture: (_) async => events.add('departure'),
        resumeAuthDeparture: () async => events.add('resume'),
      );
      addTearDown(() => sut.service.dispose());

      final result = await sut.service.signInWithEmail(
        email: 'replacement@test.com',
        password: 'password',
      );

      expect(result.success, isTrue);
      expect(events, ['departure', 'provider-auth', 'resume']);
    });

    test('failed replacement guard never reaches provider auth', () async {
      final events = <String>[];
      final shared = <String, String>{'sync_enabled': 'true'};
      final identitySwitches = <String?>[];
      var resumeCalls = 0;
      final sut = _buildAuthSut(
        authBoundaryEvents: events,
        sharedStorage: shared,
        prepareAuthDeparture: (_) async {
          throw StateError('relay delete failed');
        },
        resumeAuthDeparture: () async => resumeCalls++,
        switchLocalDataIdentity: (userId) async {
          identitySwitches.add(userId);
          return true;
        },
      );
      addTearDown(() => sut.service.dispose());

      final result = await sut.service.signInWithEmail(
        email: 'replacement@test.com',
        password: 'password',
      );

      expect(result.success, isFalse);
      expect(events, isEmpty);
      expect(sut.service.currentUser, isNotNull);
      expect(sut.client.isAuthenticated, isTrue);
      expect(shared['sync_enabled'], 'true');
      expect(identitySwitches, isEmpty);
      expect(resumeCalls, 0);
    });

    test('overlapping account replacements cannot resume each other', () async {
      final events = <String>[];
      final providerStarted = Completer<void>();
      final allowProvider = Completer<void>();
      final sut = _buildAuthSut(
        authBoundaryEvents: events,
        authBoundaryStarted: providerStarted,
        authBoundaryRelease: allowProvider.future,
        prepareAuthDeparture: (_) async => events.add('departure'),
        resumeAuthDeparture: () async => events.add('resume'),
      );
      addTearDown(() => sut.service.dispose());
      addTearDown(() {
        if (!allowProvider.isCompleted) allowProvider.complete();
      });

      final first = sut.service.signInWithEmail(
        email: 'first@test.com',
        password: 'password',
      );
      await providerStarted.future;
      final second = sut.service.signInWithEmail(
        email: 'second@test.com',
        password: 'password',
      );
      await Future<void>.delayed(Duration.zero);
      final beforeRelease = List<String>.of(events);
      allowProvider.complete();
      final results = await Future.wait([first, second]);

      expect(beforeRelease, ['departure', 'provider-auth']);
      expect(results.first.success, isTrue);
      expect(results.last.success, isFalse);
      expect(events, ['departure', 'provider-auth', 'resume']);
    });

    test('sign-out waits for an older replacement and wins last', () async {
      final events = <String>[];
      final providerStarted = Completer<void>();
      final allowProvider = Completer<void>();
      final sut = _buildAuthSut(
        authBoundaryEvents: events,
        authBoundaryStarted: providerStarted,
        authBoundaryRelease: allowProvider.future,
      );
      addTearDown(() => sut.service.dispose());
      addTearDown(() {
        if (!allowProvider.isCompleted) allowProvider.complete();
      });

      final replacement = sut.service.signInWithEmail(
        email: 'replacement@test.com',
        password: 'password',
      );
      await providerStarted.future;
      var signOutCompleted = false;
      final signOut = sut.service.signOut().then((_) {
        signOutCompleted = true;
      });
      await Future<void>.delayed(Duration.zero);

      expect(signOutCompleted, isFalse);
      allowProvider.complete();
      expect((await replacement).success, isTrue);
      await signOut;

      expect(sut.service.currentUser, isNull);
      expect(events, ['provider-auth', 'provider-sign-out']);
    });

    test('replacement lease survives auth-service reconstruction', () async {
      final coordinator = AuthDepartureCoordinator();
      final providerStarted = Completer<void>();
      final allowProvider = Completer<void>();
      final first = _buildAuthSut(
        accountReplacementCoordinator: coordinator,
        authBoundaryEvents: <String>[],
        authBoundaryStarted: providerStarted,
        authBoundaryRelease: allowProvider.future,
      );
      final rebuilt = _buildAuthSut(accountReplacementCoordinator: coordinator);
      addTearDown(() => first.service.dispose());
      addTearDown(() => rebuilt.service.dispose());
      addTearDown(() {
        if (!allowProvider.isCompleted) allowProvider.complete();
      });

      final active = first.service.signInWithEmail(
        email: 'first@test.com',
        password: 'password',
      );
      await providerStarted.future;
      final overlap = await rebuilt.service.signInWithEmail(
        email: 'second@test.com',
        password: 'password',
      );
      allowProvider.complete();

      expect(overlap.success, isFalse);
      expect((await active).success, isTrue);
    });

    test('global sign-out also waits before changing local state', () async {
      final shared = <String, String>{'sync_enabled': 'true'};
      final guardStarted = Completer<void>();
      final allowGuard = Completer<void>();
      final sut = _buildAuthSut(
        sharedStorage: shared,
        prepareAuthDeparture: (_) async {
          guardStarted.complete();
          await allowGuard.future;
        },
      );
      addTearDown(() => sut.service.dispose());

      final signOut = sut.service.signOutAllDevices();
      await guardStarted.future;
      expect(sut.service.currentUser, isNotNull);
      expect(shared['sync_enabled'], 'true');

      allowGuard.complete();
      await signOut;
      expect(sut.service.currentUser, isNull);
      expect(shared.containsKey('sync_enabled'), isFalse);
    });

    test('remote-wipe logout waits before changing local state', () async {
      final shared = <String, String>{'sync_enabled': 'true'};
      final guardStarted = Completer<void>();
      final allowGuard = Completer<void>();
      final sut = _buildAuthSut(
        sharedStorage: shared,
        prepareAuthDeparture: (_) async {
          guardStarted.complete();
          await allowGuard.future;
        },
      );
      addTearDown(() => sut.service.dispose());

      final logout = sut.service.handleCloudAccountWiped();
      await guardStarted.future;
      expect(sut.service.currentUser, isNotNull);
      expect(shared['sync_enabled'], 'true');

      allowGuard.complete();
      await logout;
      expect(sut.service.currentUser, isNull);
      expect(shared.containsKey('sync_enabled'), isFalse);
    });

    test(
      'account deletion stops before cutover when departure fails',
      () async {
        final shared = <String, String>{'sync_enabled': 'true'};
        var cutoverStarted = false;
        final sut = _buildAuthSut(
          sharedStorage: shared,
          prepareAuthDeparture: (_) async {
            throw StateError('relay delete failed');
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                cutoverStarted = true;
                return false;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();

        expect(result.success, isFalse);
        expect(cutoverStarted, isFalse);
        expect(sut.adapter.deleteUserFunctions.invocationCount, 0);
        expect(sut.service.currentUser, isNotNull);
        expect(shared['sync_enabled'], 'true');
      },
    );
  });

  group('Auth state listener (Supabase → SyncAuthState)', () {
    test(
      'signedIn AuthState transitions to SyncAuthState.authenticated',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());

        final emissions = <SyncAuthState>[];
        final sub = sut.service.authStateStream.listen(emissions.add);

        // The fake's authStateChanges fires signedIn / signedOut /
        // tokenRefreshed events. Trigger a tokenRefreshed via the
        // refresh path:
        sut.client.expireSession();
        await sut.client.refreshSession();
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }

        // After refreshSession, the fake is authenticated again →
        // SyncAuthService's _onAuthStateChange interprets a session
        // present → authenticated.
        expect(emissions, contains(SyncAuthState.authenticated));
        await sub.cancel();
      },
    );
  });

  group('Failed decryption attempt counter', () {
    test('getFailedDecryptionAttempts returns 0 by default', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      expect(await sut.service.getFailedDecryptionAttempts(), 0);
    });

    test('incrementFailedDecryptionAttempts increases the counter '
        'persistently', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final first = await sut.service.incrementFailedDecryptionAttempts();
      expect(first, 1);
      final second = await sut.service.incrementFailedDecryptionAttempts();
      expect(second, 2);
      expect(await sut.service.getFailedDecryptionAttempts(), 2);
    });

    test('resetFailedDecryptionAttempts returns the counter to 0', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      await sut.service.incrementFailedDecryptionAttempts();
      await sut.service.incrementFailedDecryptionAttempts();
      await sut.service.resetFailedDecryptionAttempts();
      expect(await sut.service.getFailedDecryptionAttempts(), 0);
    });

    test(
      'isLockedOut() returns true once attempts hit maxDecryptionAttempts',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());

        // Pre-seed the counter at the lockout threshold.
        await sut.client.writeProfile({
          'id': 'user-auth',
          'failed_decryption_attempts': SyncAuthService.maxDecryptionAttempts,
        });
        expect(await sut.service.isLockedOut(), isTrue);
      },
    );
  });

  group('getCloudDataStats', () {
    test('counts all non-deleted rows beyond remote page limits', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      const activeCount = SyncRemotePager.pageSize * 2 + 5;
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          ...List.generate(
            activeCount,
            (index) => EncryptedRow(
              syncId: 'c-${index.toString().padLeft(4, '0')}',
              encryptedContent: 'a',
              nonce: 'a',
            ),
          ),
          EncryptedRow(
            syncId: 'c-deleted',
            encryptedContent: 'a',
            nonce: 'a',
            isDeleted: true,
          ),
        ],
      );
      await sut.client.push(
        type: SyncEntityType.message,
        batch: List.generate(
          activeCount,
          (index) => EncryptedRow(
            syncId: 'm-${index.toString().padLeft(4, '0')}',
            encryptedContent: 'm',
            nonce: 'm',
            parentSyncId: 'c-0000',
          ),
        ),
      );

      final stats = await sut.service.getCloudDataStats();
      expect(stats.conversationCount, activeCount);
      expect(stats.messageCount, activeCount);
      expect(stats.hasData, isTrue);
    });

    test('surfaces a cloud-count failure instead of reporting empty', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      sut.adapter.beforeSelect = (table) {
        if (table == 'sync_conversations') {
          throw StateError('count unavailable');
        }
      };

      await expectLater(
        sut.service.getCloudDataStats(),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('hasAnyRemoteSyncRows', () {
    test('preserves the session when a legacy account profile was never '
        'initialized', () async {
      final identitySwitches = <String?>[];
      final sut = _buildAuthSut(
        switchLocalDataIdentity: (userId) async {
          identitySwitches.add(userId);
          return true;
        },
      );
      addTearDown(() => sut.service.dispose());

      expect(await sut.service.hasAnyRemoteSyncRows(), isFalse);
      expect(sut.service.currentUser, isNotNull);
      expect(sut.client.isAuthenticated, isTrue);
      expect(identitySwitches, isEmpty);
    });

    test(
      'authoritative profile tombstone still signs the session out',
      () async {
        final identitySwitches = <String?>[];
        final sut = _buildAuthSut(
          switchLocalDataIdentity: (userId) async {
            identitySwitches.add(userId);
            return true;
          },
        );
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': 'DELETED',
          'is_deleted': true,
        });

        expect(await sut.service.ensureCurrentResetGeneration(), isFalse);
        expect(sut.service.currentUser, isNull);
        expect(sut.client.isAuthenticated, isFalse);
        expect(identitySwitches, [null]);
      },
    );

    test(
      'migration inventory rejects a generation mismatch without signing out',
      () async {
        final identitySwitches = <String?>[];
        final sut = _buildAuthSut(
          sharedStorage: {'sync_reset_generation': '1'},
          switchLocalDataIdentity: (userId) async {
            identitySwitches.add(userId);
            return true;
          },
        );
        addTearDown(() => sut.service.dispose());
        await _installActiveSyncProfile(sut);

        expect(await sut.service.hasAnyRemoteSyncRows(), isFalse);
        expect(sut.service.currentUser, isNotNull);
        expect(sut.client.isAuthenticated, isTrue);
        expect(identitySwitches, isEmpty);
      },
    );

    test('reports an entirely empty remote sync store', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);

      expect(await sut.service.hasAnyRemoteSyncRows(), isFalse);
      expect(sut.adapter.requestedTables, [
        'user_sync_profiles',
        'sync_folders',
        'sync_conversations',
        'sync_messages',
        'sync_tool_data',
        'sync_cost_events',
        'sync_agent_memories',
        'sync_agent_runs',
        'sync_agent_skills',
        'sync_conversation_preferences',
        'sync_agent_skill_files',
        'sync_tasks',
        'sync_workspace_files',
        'sync_attachments',
        'user_sync_profiles',
      ]);
    });

    test(
      'logs the exact failed remote table without exception content',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'remote-sync-inventory-diagnostics-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final file = File('${directory.path}/app_logs.txt');
        await file.create();
        final logger = AppLogger.forTesting(logFile: file);
        final sut = _buildAuthSut(diagnosticLogger: logger);
        addTearDown(() => sut.service.dispose());
        await _installActiveSyncProfile(sut);
        sut.adapter.beforeSelect = (table) {
          if (table == 'sync_messages') {
            throw StateError('PRIVATE_REMOTE_FAILURE');
          }
        };

        await expectLater(
          sut.service.hasAnyRemoteSyncRows(),
          throwsA(isA<StateError>()),
        );
        await logger.waitForPendingWrites();

        final diagnostics = await file.readAsString();
        expect(
          diagnostics,
          contains(
            'operation=legacy_guest_sync_confirmation '
            'stage=inventory_sync_messages status=failed',
          ),
        );
        expect(diagnostics, contains('errorCode=unknown_recovery'));
        expect(diagnostics, isNot(contains('PRIVATE_REMOTE_FAILURE')));
      },
    );

    test('counts tombstones as existing remote account history', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);
      await sut.client.push(
        type: SyncEntityType.folder,
        batch: [
          EncryptedRow(
            syncId: 'deleted-folder',
            encryptedContent: 'ciphertext',
            nonce: 'nonce',
            isDeleted: true,
          ),
        ],
      );

      expect(await sut.service.hasAnyRemoteSyncRows(), isTrue);
    });

    test('permits a same-owner quiesced database replacement read', () async {
      final sut = _buildAuthSut(
        partitionStatus: () => LocalDataPartitionStatus.switching,
      );
      addTearDown(() => sut.service.dispose());
      await _installActiveSyncProfile(sut);

      expect(await sut.service.hasAnyRemoteSyncRows(), isFalse);
    });

    test('fails closed for mismatched and errored transition owners', () async {
      final mismatch = _buildAuthSut(
        partitionStatus: () => LocalDataPartitionStatus.switching,
        partitionUserId: 'different-partition-owner',
      );
      addTearDown(() => mismatch.service.dispose());
      await expectLater(
        mismatch.service.hasAnyRemoteSyncRows(),
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.identityMismatch,
          ),
        ),
      );

      final errored = _buildAuthSut(
        partitionStatus: () => LocalDataPartitionStatus.error,
      );
      addTearDown(() => errored.service.dispose());
      await expectLater(
        errored.service.hasAnyRemoteSyncRows(),
        throwsA(
          isA<SyncOwnershipException>().having(
            (error) => error.failure,
            'failure',
            SyncOwnershipFailure.partitionNotReady,
          ),
        ),
      );
    });

    test(
      'does not count encryption identity metadata as account content',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': 'salt-only',
          'is_deleted': false,
        });

        expect(await sut.service.hasAnyRemoteSyncRows(), isFalse);
      },
    );

    for (final column in const [
      'encrypted_api_keys',
      'encrypted_model_settings',
      'encrypted_web_search_settings',
      'encrypted_title_gen_settings',
      'encrypted_system_prompts',
      'encrypted_chat_retention_settings',
    ]) {
      test('counts profile content payload $column', () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'encryption_salt': 'identity-metadata',
          'is_deleted': false,
          column: 'encrypted-content',
        });

        expect(await sut.service.hasAnyRemoteSyncRows(), isTrue);
      });
    }
  });

  group('typed remote deadlines', () {
    test(
      'remote table inventory uses the injected read policy',
      () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(() => sut.service.dispose());
        await _installActiveSyncProfile(sut);
        sut.adapter.beforeSelect = (table) {
          if (table == 'sync_folders') return _neverCompletes<void>();
        };

        await expectLater(
          sut.service.hasAnyRemoteSyncRows(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'profile-content inventory uses the injected read policy',
      () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(() => sut.service.dispose());
        await _installActiveSyncProfile(sut);
        var profileReads = 0;
        sut.adapter.beforeSelect = (table) {
          if (table != 'user_sync_profiles') return null;
          profileReads++;
          if (profileReads == 2) return _neverCompletes<void>();
        };

        await expectLater(
          sut.service.hasAnyRemoteSyncRows(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );
        expect(profileReads, 2);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    final rpcCases =
        <
          ({
            String name,
            String rpc,
            Future<Object?> Function(SyncAuthService service) invoke,
          })
        >[
          (
            name: 'Argon2id capability activation',
            rpc: 'activate_argon2id_sync_write_capability_v3',
            invoke: (service) => service.isArgon2idSyncWriteEnabled(),
          ),
          (
            name: 'ciphertext bootstrap',
            rpc: 'bootstrap_sync_ciphertext_session_v4',
            invoke: (service) => service.bootstrapCiphertextSession(),
          ),
          (
            name: 'Argon2id migration begin',
            rpc: 'begin_argon2id_sync_ciphertext_migration_v3',
            invoke: (service) => service.beginArgon2idSyncCiphertextMigration(),
          ),
          (
            name: 'AAD migration begin',
            rpc: 'begin_aad_sync_ciphertext_migration',
            invoke: (service) => service.beginAadSyncCiphertextMigration(),
          ),
          (
            name: 'Argon2id migration completion',
            rpc: 'complete_argon2id_sync_ciphertext_migration',
            invoke: (service) async {
              await service.completeArgon2idSyncCiphertextMigration(
                verifierCiphertext: 'ciphertext',
                verifierNonce: 'nonce',
                profileCiphertexts: const {},
                profileUpdatedAt: '2026-07-28T00:00:00.000Z',
                legacyBlobCount: 0,
              );
              return null;
            },
          ),
          (
            name: 'AAD migration completion',
            rpc: 'complete_aad_sync_ciphertext_migration',
            invoke: (service) async {
              await service.completeAadSyncCiphertextMigration(
                verifierCiphertext: 'ciphertext',
                verifierNonce: 'nonce',
                profileCiphertexts: const {},
                profileUpdatedAt: '2026-07-28T00:00:00.000Z',
                legacyBlobCount: 0,
              );
              return null;
            },
          ),
          (
            name: 'failed-decryption increment',
            rpc: 'increment_own_failed_decryption_attempts',
            invoke: (service) => service.incrementFailedDecryptionAttempts(),
          ),
          (
            name: 'failed-decryption reset',
            rpc: 'reset_own_failed_decryption_attempts',
            invoke: (service) async {
              await service.resetFailedDecryptionAttempts();
              return null;
            },
          ),
        ];

    for (final rpcCase in rpcCases) {
      test(
        '${rpcCase.name} surfaces BoundedRemoteTimeout',
        () async {
          final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
          addTearDown(() => sut.service.dispose());
          sut.adapter.beforeRpc = (functionName) {
            if (functionName == rpcCase.rpc) return _neverCompletes<void>();
          };

          await expectLater(
            rpcCase.invoke(sut.service),
            throwsA(isA<BoundedRemoteTimeout>()),
          );
        },
        timeout: const Timeout(Duration(seconds: 2)),
      );
    }

    test(
      'ciphertext bootstrap exports SQLSTATE without server content',
      () async {
        installPlatformFailureClassifier();
        final capture = SilentErrorLogCapture()..install();
        addTearDown(capture.clear);
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        sut.adapter.beforeRpc = (name) {
          if (name == 'bootstrap_sync_ciphertext_session_v4') {
            throw const PostgrestException(
              code: 'PT409',
              message: 'private-canary',
              details: 'private-canary',
              hint: 'private-canary',
            );
          }
        };
        await expectLater(
          sut.service.bootstrapCiphertextSession(),
          throwsA(isA<PostgrestException>()),
        );
        final receipt = capture.lines.singleWhere(
          (line) => line.contains('operation=bootstrap_ciphertext_session'),
        );
        expect(receipt, contains('event=performance.bounded_operation.failed'));
        expect(receipt, contains('errorCode=remote_database_rejected'));
        expect(receipt, contains('serverCode=PT409'));
        expect(capture.lines.join(), isNot(contains('private-canary')));
      },
    );

    test(
      'a fast non-timeout bootstrap failure is not logged as a timeout',
      () async {
        // chatapp-hx98.5: a fast network error was logged as
        // `sync.push.timed_out operation=bootstrap_ciphertext_session` with
        // `timedOut=false`. Only a real deadline may use the timed_out id.
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        sut.adapter.beforeRpc = (functionName) {
          if (functionName == 'bootstrap_sync_ciphertext_session_v4') {
            throw const SocketException('network unreachable');
          }
        };

        await expectLater(
          sut.service.bootstrapCiphertextSession(),
          throwsA(
            isA<SyncReasonException>().having(
              (e) => e.reason,
              'reason',
              SyncStatusReason.networkErrorWillRetry,
            ),
          ),
        );

        final lines = logLines
            .where((line) => line.contains('bootstrap_ciphertext_session'))
            .toList();
        expect(lines, hasLength(1));
        expect(
          lines.single,
          contains('event=performance.bounded_operation.failed'),
        );
        expect(lines.single, contains('boundedEvent=sync_push_timed_out'));
        expect(lines.single, contains('timedOut=false'));
        expect(lines.single, isNot(contains('event=sync.push.timed_out')));
      },
    );

    test(
      'unknown failed-attempt increment does not consume a second attempt',
      () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'failed_decryption_attempts': 0,
        });
        var fallbackUpdates = 0;
        sut.adapter.afterUpdate = (table) {
          if (table == 'user_sync_profiles') fallbackUpdates++;
        };
        sut.adapter.afterRpc = (functionName) {
          if (functionName == 'increment_own_failed_decryption_attempts') {
            return _neverCompletes<void>();
          }
        };

        await expectLater(
          sut.service.incrementFailedDecryptionAttempts(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );

        expect(
          (await sut.client.readProfile())?['failed_decryption_attempts'],
          1,
        );
        expect(fallbackUpdates, 0);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );

    test(
      'unknown failed-attempt reset does not issue a fallback profile write',
      () async {
        final sut = _buildAuthSut(timeouts: _tinyAuthTimeouts);
        addTearDown(() => sut.service.dispose());
        await sut.client.writeProfile({
          'id': 'user-auth',
          'failed_decryption_attempts': 3,
        });
        var fallbackUpdates = 0;
        sut.adapter.afterUpdate = (table) {
          if (table == 'user_sync_profiles') fallbackUpdates++;
        };
        sut.adapter.afterRpc = (functionName) {
          if (functionName == 'reset_own_failed_decryption_attempts') {
            return _neverCompletes<void>();
          }
        };

        await expectLater(
          sut.service.resetFailedDecryptionAttempts(),
          throwsA(isA<BoundedRemoteTimeout>()),
        );

        expect(
          (await sut.client.readProfile())?['failed_decryption_attempts'],
          0,
        );
        expect(fallbackUpdates, 0);
      },
      timeout: const Timeout(Duration(seconds: 2)),
    );
  });

  group('deleteAccount local partition cutover', () {
    test(
      'capability resume completes without authenticated transport',
      () async {
        final sut = _buildAuthSut();
        final capabilityClient = _DeleteUserFunctionsClient(null);
        addTearDown(() => sut.service.dispose());

        await SyncAuthService.deleteRemoteAccountForIntent(
          sut.adapter,
          LocalDataAccountErasureIntent(
            identity: LocalDataIdentity.authenticated('user-auth'),
            capability: 'test-capability',
          ),
          capabilityClient: capabilityClient,
        );

        expect(capabilityClient.invocationCount, 1);
        expect(sut.adapter.deleteUserFunctions.invocationCount, 0);
      },
    );

    test(
      'capability resume uses verified auth only to start a new saga',
      () async {
        final sut = _buildAuthSut();
        final capabilityClient = _DeleteUserFunctionsClient(null)
          ..status = 401
          ..data = const <String, dynamic>{'error': 'valid_jwt_required'};
        addTearDown(() => sut.service.dispose());

        await SyncAuthService.deleteRemoteAccountForIntent(
          sut.adapter,
          LocalDataAccountErasureIntent(
            identity: LocalDataIdentity.authenticated('user-auth'),
            capability: 'test-capability',
          ),
          capabilityClient: capabilityClient,
        );

        expect(capabilityClient.invocationCount, 1);
        expect(sut.adapter.deleteUserFunctions.invocationCount, 1);
      },
    );

    test('retryable saga failure preserves capability and delay', () async {
      final sut = _buildAuthSut();
      final capabilityClient = _DeleteUserFunctionsClient(null)
        ..status = 503
        ..data = const <String, dynamic>{
          'error': 'deletion_step_failed',
          'retryable': true,
          'retry_after_seconds': 19,
        };
      addTearDown(() => sut.service.dispose());

      await expectLater(
        SyncAuthService.deleteRemoteAccountForIntent(
          sut.adapter,
          LocalDataAccountErasureIntent(
            identity: LocalDataIdentity.authenticated('user-auth'),
            capability: 'test-capability',
          ),
          capabilityClient: capabilityClient,
        ),
        throwsA(
          isA<RemoteAccountDeletionPending>().having(
            (error) => error.retryDelay,
            'retryDelay',
            const Duration(seconds: 19),
          ),
        ),
      );
      expect(capabilityClient.invocationCount, 1);
      expect(sut.adapter.deleteUserFunctions.invocationCount, 0);
    });

    test('202 retryable false pauses with the same capability', () async {
      final sut = _buildAuthSut();
      final capabilityClient = _DeleteUserFunctionsClient(null)
        ..status = 202
        ..data = const <String, dynamic>{
          'success': false,
          'pending': true,
          'status': 'hermes',
          'reason': 'inventory_unqualified',
          'retryable': false,
          'retry_after_seconds': 5,
          'hermes_cleanup': 'pending',
        };
      addTearDown(() => sut.service.dispose());
      final intent = LocalDataAccountErasureIntent(
        identity: LocalDataIdentity.authenticated('user-auth'),
        capability: 'test-capability',
      );

      await expectLater(
        SyncAuthService.deleteRemoteAccountForIntent(
          sut.adapter,
          intent,
          capabilityClient: capabilityClient,
        ),
        throwsA(
          isA<RemoteAccountDeletionPending>()
              .having((error) => error.retryable, 'retryable', isFalse)
              .having(
                (error) => error.pausedReason,
                'pausedReason',
                RemoteAccountDeletionPausedReason.inventoryUnqualified,
              )
              .having(
                (error) => error.retryDelay,
                'retryDelay',
                const Duration(seconds: 5),
              ),
        ),
      );
      expect(capabilityClient.lastBody, {
        'user_id': 'user-auth',
        'deletion_capability': 'test-capability',
      });
      expect(capabilityClient.invocationCount, 1);
    });

    test(
      'invalid deletion reply has a stable code instead of StateError',
      () async {
        final sut = _buildAuthSut(
          deleteUserData: const <String, dynamic>{'success': true},
        );
        addTearDown(() => sut.service.dispose());
        await expectLater(
          SyncAuthService.deleteRemoteAccountForIntent(
            sut.adapter,
            LocalDataAccountErasureIntent(
              identity: LocalDataIdentity.authenticated('user-auth'),
              capability: 'test-capability',
            ),
          ),
          throwsA(
            isA<LoggableError>().having(
              (error) => error.errorCode,
              'errorCode',
              'remote_account_deletion_response_invalid',
            ),
          ),
        );
      },
    );

    test('failed cutover returns and logs a stable code', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final sut = _buildAuthSut(
        deleteLocalAccountAndActivateGuest:
            ({
              required expectedIdentity,
              required isCurrent,
              required canRetry,
              required deleteRemoteAccount,
              required confirmedRemoteIntent,
              required clearAuthStorage,
              required finalizeDeletion,
            }) async => false,
      );
      addTearDown(() => sut.service.dispose());
      final result = await sut.service.deleteAccount();
      expect(result.errorCode, 'local_account_deletion_cutover_failed');
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.account_delete.failed'),
            contains('errorCode=local_account_deletion_cutover_failed'),
          ),
        ),
      );
    });

    test(
      'restored owner auth fallback preserves explicit Hermes retry intent',
      () async {
        final sut = _buildAuthSut();
        addTearDown(() => sut.service.dispose());
        final capabilityClient = _DeleteUserFunctionsClient(null)
          ..status = 401
          ..data = const <String, dynamic>{'error': 'valid_jwt_required'};
        await SyncAuthService.deleteRemoteAccountForIntent(
          sut.adapter,
          LocalDataAccountErasureIntent(
            identity: LocalDataIdentity.authenticated('user-auth'),
            capability: 'restored-capability',
          ),
          capabilityClient: capabilityClient,
          retryHermesCleanup: true,
        );
        expect(sut.adapter.deleteUserFunctions.lastBody, {
          'user_id': 'user-auth',
          'deletion_capability': 'restored-capability',
          'retry_hermes_cleanup': true,
        });
      },
    );

    for (final failure in [
      (
        status: 409,
        data: {'error': 'operation_binding_mismatch'},
        code: 'remote_account_deletion_binding_mismatch',
      ),
      (
        status: 403,
        data: {'error': 'authorization_required'},
        code: 'remote_account_deletion_authorization_required',
      ),
      (
        status: 202,
        data: {'pending': true, 'retryable': false, 'reason': 'unexpected'},
        code: 'remote_account_deletion_response_invalid',
      ),
    ]) {
      test(
        'deletion refusal ${failure.status} retains a stable code in exported logs',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final sut = _buildAuthSut(
            deleteUserStatus: failure.status,
            deleteUserData: failure.data,
            deleteLocalAccountAndActivateGuest:
                ({
                  required expectedIdentity,
                  required isCurrent,
                  required canRetry,
                  required deleteRemoteAccount,
                  required confirmedRemoteIntent,
                  required clearAuthStorage,
                  required finalizeDeletion,
                }) async {
                  await deleteRemoteAccount();
                  fail('refused deletion must not reach local cleanup');
                },
          );
          addTearDown(() => sut.service.dispose());
          final result = await sut.service.deleteAccount();
          expect(result.success, isFalse);
          expect(result.errorCode, failure.code);
          expect(
            logs,
            contains(
              allOf(
                contains('event=sync.account_delete.failed'),
                contains('errorCode=${failure.code}'),
              ),
            ),
          );
        },
      );
    }

    test(
      'concurrent delete requests share one intent and remote operation',
      () async {
        final createStarted = Completer<void>();
        final allowCreate = Completer<void>();
        var createCalls = 0;
        late LocalDataAccountErasureIntent selected;
        final sut = _buildAuthSut(
          onPersistDeletionIntent: (intent) async {
            createCalls++;
            createStarted.complete();
            await allowCreate.future;
            selected = intent;
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                await deleteRemoteAccount();
                await clearAuthStorage();
                await finalizeDeletion();
                return true;
              },
        );
        addTearDown(() => sut.service.dispose());

        final first = sut.service.deleteAccount();
        await createStarted.future;
        final second = sut.service.deleteAccount();
        expect(identical(first, second), isTrue);
        allowCreate.complete();

        final results = await Future.wait([first, second]);
        expect(results.every((result) => result.success), isTrue);
        expect(createCalls, 1);
        expect(sut.adapter.deleteUserFunctions.invocationCount, 1);
        expect(sut.adapter.deleteUserFunctions.lastBody, {
          'user_id': 'user-auth',
          'deletion_capability': selected.capability,
        });
      },
    );

    test(
      'erases outgoing account while usable before Guest and returns afterward',
      () async {
        final events = <String>[];
        late LocalDataAccountErasureIntent confirmed;
        var outgoingGraphUsable = true;
        var guestPublished = false;
        final sut = _buildAuthSut(
          deletionEvents: events,
          deleteUserData: const <String, dynamic>{
            'success': true,
            'status': 'completed',
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                events.add('cutover-start');
                events.add('writers-quiesced');
                await deleteRemoteAccount();
                confirmed = confirmedRemoteIntent()!;
                expect(confirmed.identity, expectedIdentity);
                await clearAuthStorage();
                if (!outgoingGraphUsable || guestPublished) {
                  throw StateError(
                    'outgoing graph closed before local erasure',
                  );
                }
                events.add('wipe-outgoing-graph');
                outgoingGraphUsable = false;
                await finalizeDeletion();
                guestPublished = true;
                events.add('publish-guest');
                return true;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();
        events.add('delete-returned');

        expect(result.success, isTrue);
        expect(sut.adapter.deleteUserFunctions.invocationCount, 1);
        expect(sut.adapter.deleteUserFunctions.lastBody, {
          'user_id': 'user-auth',
          'deletion_capability': confirmed.capability,
        });
        expect(sut.service.currentUser, isNull);
        expect(events, [
          'cutover-start',
          'writers-quiesced',
          'persist-intent',
          'server-delete',
          'secure-delete:sync_enabled',
          'secure-delete:sync_encryption_salt',
          'secure-delete:sync_pending_encryption_identity',
          'secure-delete:attachment_sync_enabled',
          'wipe-outgoing-graph',
          'clear-intent',
          'publish-guest',
          'delete-returned',
        ]);
      },
    );

    test(
      'resume after quiescence reuses the capability before local erasure',
      () async {
        final events = <String>[];
        LocalDataAccountErasureIntent? pendingIntent;
        var clearIntentCalled = false;
        late String capability;
        late _AuthSut sut;
        sut = _buildAuthSut(
          deletionEvents: events,
          deleteUserStatus: 202,
          deleteUserData: const <String, dynamic>{
            'success': false,
            'pending': true,
            'status': 'quiescing',
            'retry_after_seconds': 1080,
          },
          onPersistDeletionIntent: (intent) async {
            pendingIntent = intent;
            capability = intent.capability;
          },
          clearLocalAccountErasureIntent: (_) async {
            clearIntentCalled = true;
            pendingIntent = null;
          },
          onAccountDeletionPending: (identity, pending) {
            expect(identity, LocalDataIdentity.authenticated('user-auth'));
            expect(pending.retryDelay, const Duration(minutes: 18));
            events.add('pending-state');
          },
          waitForAccountDeletionRetry: (delay) async {
            expect(delay, const Duration(minutes: 18));
            expect(pendingIntent, isNotNull);
            expect(events, contains('pending-state'));
            expect(clearIntentCalled, isFalse);
            expect(events, isNot(contains('local-erase')));
            events.add('server-pending');
            sut.adapter.deleteUserFunctions
              ..status = 200
              ..data = const <String, dynamic>{
                'success': true,
                'status': 'completed',
              };
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                events.add('writers-quiesced');
                await deleteRemoteAccount();
                await clearAuthStorage();
                events.add('local-erase');
                await finalizeDeletion();
                return true;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();

        expect(result.success, isTrue);
        expect(pendingIntent, isNull);
        expect(clearIntentCalled, isTrue);
        expect(
          events,
          containsAllInOrder([
            'writers-quiesced',
            'server-pending',
            'local-erase',
          ]),
        );
        expect(sut.adapter.deleteUserFunctions.invocationCount, 2);
        expect(sut.adapter.deleteUserFunctions.bodies, [
          {'user_id': 'user-auth', 'deletion_capability': capability},
          {'user_id': 'user-auth', 'deletion_capability': capability},
        ]);
      },
    );

    test('Hermes request bodies are false, true once, then false', () async {
      LocalDataAccountErasureIntent? pendingIntent;
      var retryWaits = 0;
      var localCleanupStarted = false;
      final sut = _buildAuthSut(
        onPersistDeletionIntent: (intent) async {
          pendingIntent = intent;
        },
        clearLocalAccountErasureIntent: (_) async {
          pendingIntent = null;
        },
        waitForAccountDeletionRetry: (_) async => retryWaits++,
        deleteLocalAccountAndActivateGuest:
            ({
              required expectedIdentity,
              required isCurrent,
              required canRetry,
              required deleteRemoteAccount,
              required confirmedRemoteIntent,
              required clearAuthStorage,
              required finalizeDeletion,
            }) async {
              await deleteRemoteAccount();
              await clearAuthStorage();
              localCleanupStarted = true;
              await finalizeDeletion();
              return true;
            },
      );
      addTearDown(() => sut.service.dispose());
      sut.adapter.deleteUserFunctions.scriptedResponses.addAll([
        (
          status: 202,
          data: const <String, dynamic>{
            'success': false,
            'pending': true,
            'status': 'hermes',
            'reason': 'automatic_retries_exhausted',
            'retryable': false,
            'retry_after_seconds': 5,
            'hermes_cleanup': 'pending',
          },
        ),
        (
          status: 202,
          data: const <String, dynamic>{
            'success': false,
            'pending': true,
            'status': 'hermes',
            'reason': 'cleanup_pending',
            'retryable': true,
            'retry_after_seconds': 1,
            'hermes_cleanup': 'pending',
          },
        ),
        (
          status: 200,
          data: const <String, dynamic>{'success': true, 'status': 'completed'},
        ),
      ]);

      final result = await sut.service.deleteAccount();

      expect(result.success, isFalse);
      expect(retryWaits, 0);
      expect(localCleanupStarted, isFalse);
      expect(pendingIntent, isNotNull);
      expect(sut.service.isAccountDeletionPending, isTrue);
      expect(sut.service.currentUser, isNotNull);
      expect(sut.adapter.deleteUserFunctions.invocationCount, 1);

      final capability = pendingIntent!.capability;
      final retried = await sut.service.deleteAccount();

      expect(retried.success, isTrue);
      expect(sut.service.isAccountDeletionPending, isFalse);
      expect(sut.adapter.deleteUserFunctions.invocationCount, 3);
      expect(sut.adapter.deleteUserFunctions.bodies, [
        {'user_id': 'user-auth', 'deletion_capability': capability},
        {
          'user_id': 'user-auth',
          'deletion_capability': capability,
          'retry_hermes_cleanup': true,
        },
        {'user_id': 'user-auth', 'deletion_capability': capability},
      ]);
      expect(retryWaits, 1);
      expect(pendingIntent, isNull);
      expect(localCleanupStarted, isTrue);
      expect(sut.service.currentUser, isNull);
    });

    test(
      'local cleanup failure remains signed in and reports fail-closed error',
      () async {
        final events = <String>[];
        final sut = _buildAuthSut(
          deletionEvents: events,
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                events.add('cutover-start');
                await deleteRemoteAccount();
                await clearAuthStorage();
                events.add('local-cleanup-failed');
                return false;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();

        expect(result.success, isFalse);
        expect(result.error, contains('local cleanup will resume safely'));
        expect(sut.adapter.deleteUserFunctions.invocationCount, 1);
        expect(sut.service.currentUser, isNotNull);
        expect(sut.service.currentState, SyncAuthState.error);
        expect(events, isNot(contains('publish-guest')));
      },
    );

    test(
      'quiescence failure creates no intent and never invokes delete-user',
      () async {
        LocalDataAccountErasureIntent? pendingIntent;
        final sut = _buildAuthSut(
          onPersistDeletionIntent: (intent) async {
            pendingIntent = intent;
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                return false;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();

        expect(result.success, isFalse);
        expect(sut.adapter.deleteUserFunctions.invocationCount, 0);
        expect(pendingIntent, isNull);
        expect(sut.service.isAccountDeletionPending, isFalse);
        expect(sut.service.currentState, SyncAuthState.error);
      },
    );

    test(
      'server deletion failure retains the intent without local cleanup',
      () async {
        var cutoverCalled = false;
        LocalDataAccountErasureIntent? pendingIntent;
        var intentCleared = false;
        final sut = _buildAuthSut(
          deleteUserStatus: 503,
          onPersistDeletionIntent: (intent) async {
            pendingIntent = intent;
          },
          clearLocalAccountErasureIntent: (intent) async {
            intentCleared = true;
            pendingIntent = null;
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                cutoverCalled = true;
                await deleteRemoteAccount();
                return true;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();

        expect(result.success, isFalse);
        expect(cutoverCalled, isTrue);
        expect(
          pendingIntent?.identity,
          LocalDataIdentity.authenticated('user-auth'),
        );
        expect(intentCleared, isFalse);
        expect(sut.service.currentUser, isNotNull);
        expect(sut.service.currentState, SyncAuthState.error);
      },
    );

    test(
      '2xx success without terminal status retains intent and account data',
      () async {
        LocalDataAccountErasureIntent? pendingIntent;
        var intentCleared = false;
        var localCleanupStarted = false;
        final sut = _buildAuthSut(
          deleteUserData: const <String, dynamic>{'success': true},
          onPersistDeletionIntent: (intent) async {
            pendingIntent = intent;
          },
          clearLocalAccountErasureIntent: (_) async {
            intentCleared = true;
            pendingIntent = null;
          },
          deleteLocalAccountAndActivateGuest:
              ({
                required expectedIdentity,
                required isCurrent,
                required canRetry,
                required deleteRemoteAccount,
                required confirmedRemoteIntent,
                required clearAuthStorage,
                required finalizeDeletion,
              }) async {
                await deleteRemoteAccount();
                localCleanupStarted = true;
                await clearAuthStorage();
                return true;
              },
        );
        addTearDown(() => sut.service.dispose());

        final result = await sut.service.deleteAccount();

        expect(result.success, isFalse);
        expect(pendingIntent, isNotNull);
        expect(intentCleared, isFalse);
        expect(localCleanupStarted, isFalse);
        expect(sut.service.currentUser, isNotNull);
      },
    );
  });

  group('Attachment sync persistence', () {
    test('default value is false when no key is present in '
        'SecureStorage', () async {
      final sut = _buildAuthSut();
      addTearDown(() => sut.service.dispose());

      final enabled = await sut.service.getAttachmentSyncEnabled();
      expect(enabled, isFalse);
    });

    test('setAttachmentSyncEnabled(true) persists "true" and a fresh '
        'instance reads it back', () async {
      final shared = <String, String>{};
      final sut1 = _buildAuthSut(sharedStorage: shared);
      await sut1.service.setAttachmentSyncEnabled(true);
      await sut1.service.dispose();

      // Build a second service with the SAME storage backing —
      // simulates an app restart.
      final sut2 = _buildAuthSut(sharedStorage: shared);
      addTearDown(() => sut2.service.dispose());

      final value = await sut2.service.getAttachmentSyncEnabled();
      expect(
        value,
        isTrue,
        reason: 'attachment-sync flag must survive restart',
      );
    });
  });
}

const _profileFakeKey = 'synthetic-sync-auth-profile-key';

BackendBuildProfile _internalProfile() {
  return DeploymentFixtures.validateForTesting(
    values: <String, Object?>{
      BackendBuildProfileDefines.profile:
          BackendBuildProfile.internalStagingMarker,
      BackendBuildProfileDefines.hermesEnvironment: 'staging',
      BackendBuildProfileDefines.hermesRelayOrigin:
          DeploymentFixtures.internalStagingHermesRelayOrigin,
      BackendBuildProfileDefines.supabaseUrl:
          DeploymentFixtures.internalStagingSupabaseUrl,
      BackendBuildProfileDefines.supabasePublishableKey: _profileFakeKey,
      BackendBuildProfileDefines.firebaseProjectId:
          DeploymentFixtures.internalStagingFirebaseProjectId,
      BackendBuildProfileDefines.firebaseProjectNumber:
          DeploymentFixtures.internalStagingFirebaseProjectNumber,
      BackendBuildProfileDefines.firebaseAppId:
          DeploymentFixtures.internalStagingFirebaseAppId,
      BackendBuildProfileDefines.androidPackageName:
          DeploymentFixtures.internalStagingAndroidPackageName,
      BackendBuildProfileDefines.googleWebClientId:
          DeploymentFixtures.internalStagingGoogleWebClientId,
      BackendBuildProfileDefines.revenueCatEnabled: false,
      BackendBuildProfileDefines.sentryEnabled: false,
      BackendBuildProfileDefines.serverFreeTierEnabled: false,
    },
    flutterAppFlavor: BackendBuildProfile.internalStagingFlutterFlavor,
    expectedPublishableKeySha256: sha256
        .convert(utf8.encode(_profileFakeKey))
        .toString(),
  );
}
