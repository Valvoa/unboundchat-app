// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart'
    show AnalyticsService;
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_public_key.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/auth/sync_sign_in_service.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'package:unboundchat/services/sync/sync_auth_browser.dart';
import 'package:unboundchat/services/sync/sync_auth_failure.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import '../../../helpers/recording_browser_profile_engine.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/controlled_deadline_clock.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/service_failure_logs.dart';

import '../../../helpers/export_picker.dart' show ExportPicker;

Future<void> _heldCandidate({
  bool fresh = false,
  bool reject = false,
  bool refuse = false,
  String? sourceSentinel,
  String? malformedToken,
}) async {
  final checkSinks = sourceSentinel != null;
  final rotate = !reject && !refuse;
  final release = Completer<void>();
  final fixture = _SdkFixture()
    ..freshInstall = fresh
    ..rejectHeldRefresh = reject
    ..failProfile = refuse
    ..rotateAccessTokens = rotate
    ..refreshServerSession = null
    ..unreadableRefreshToken = malformedToken
    ..profileRelease = release.future;
  final scratch = Platform.environment['UNBOUND_TEST_SCRATCH'];
  final directory =
      await (scratch == null ? Directory.systemTemp : Directory(scratch))
          .createTemp('candidate-');
  addTearDown(() => directory.delete(recursive: true));
  final file = File('${directory.path}/session.log');
  final logger = AppLogger.forTesting(
    logFile: file,
    initialized: false,
    trailClock: () => 0,
  );
  final previous = AppLogger.instance;
  AppLogger.instanceForTesting = logger;
  addTearDown(() => AppLogger.instanceForTesting = previous);
  final lines = <String>[], debug = <String>[], printed = <String>[];
  final crumbs = <(String, String?, String?, Map<String, Object?>?)>[];
  final previousDebug = debugPrint;
  debugPrint = (message, {wrapWidth}) => debug.add(message ?? '');
  addTearDown(() => debugPrint = previousDebug);
  logger.installSessionSink(lines.add);
  logger.installBreadcrumbSink((id, {category, type, data}) {
    crumbs.add((id, category, type, data));
  });
  if (checkSinks) await logger.init();
  const cancelled = 'sync.authentication.cancelled';
  const degraded = 'sync.authentication.degraded';
  const stage = 'candidate_session_identity';
  final rpc = <Map<String, dynamic>>[];
  SharedPreferences.setMockInitialValues({
    AnalyticsService.enabledPreferenceKey: true,
    'analytics_enabled_explicit': true,
  });
  final analytics = AnalyticsService(
    emitRemotely: true,
    localDebugSink: (_) {},
    rpc: (name, params) async {
      if (name == 'record_app_log_v2') rpc.add(params);
      return 'recorded';
    },
  );
  addTearDown(analytics.dispose);
  await analytics.initialize();
  logger.installRemoteSink(analytics);
  await runZoned(
    () async {
      await fixture.initialize();
      addTearDown(fixture.close);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      final prior = fixture.client.auth.currentSession;
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-refresh-rotated',
        ),
      );
      await fixture.profileEntered.future;
      final candidate = fixture.client.auth.currentSession!;
      var caught = false;
      try {
        if (!refuse) await fixture.client.auth.refreshSession();
      } on AuthApiException catch (error) {
        caught = error.statusCode == '400' && error.code == null;
      }
      expect(caught, reject);
      if (reject) {
        expect(
          fixture.requests.where((request) {
            return request.url.path.endsWith('/token') &&
                request.url.queryParameters['grant_type'] == 'refresh_token';
          }).length,
          1,
        );
      }
      final held = fixture.client.auth.currentSession;
      expect(held == null, reject);
      if (refuse) expect(held?.accessToken == candidate.accessToken, isTrue);
      if (rotate) {
        expect(held?.accessToken == candidate.accessToken, isFalse);
        expect(held?.user.id == candidate.user.id, isTrue);
        decodeJwt(candidate.accessToken);
      }
      if (reject || rotate) {
        var invalid = false;
        try {
          decodeJwt((reject ? candidate : held!).accessToken);
        } on AuthInvalidJwtException catch (error) {
          invalid =
              sourceSentinel == null || error.message.contains(sourceSentinel);
        }
        expect(
          invalid,
          isTrue,
          reason: 'typed decode exception contains proof',
        );
      }
      if (checkSinks) {
        expect(held?.accessToken == fixture.unreadableRefreshToken, isTrue);
      }
      expect(crumbs.where((row) => row.$1 == cancelled).length, 0);
      logger.clearEventTrailForTesting();
      final stats = logger.getSessionStats();
      final buckets = Map<String, int>.of(
        stats['error_types'] as Map<String, int>,
      );
      release.complete();
      expect(
        await callback,
        refuse
            ? OwnedAuthCallbackDisposition.refused
            : OwnedAuthCallbackDisposition.unavailable,
      );
      expect((await flow).success, isFalse);
      final expected = rotate ? held : (refuse ? prior : null);
      expect(
        fixture.client.auth.currentSession?.accessToken ==
            expected?.accessToken,
        isTrue,
      );
      expect(fixture.logoutBearers.length, rotate ? 0 : 1);
      if (!rotate) {
        expect(
          fixture.logoutBearers.single == 'Bearer ${candidate.accessToken}',
          isTrue,
        );
        expect(fixture.logoutCallers.single, refuse && fresh);
        final request = fixture.requests.singleWhere(
          (r) => r.url.path.endsWith('/logout'),
        );
        expect(
          request.url.queryParameters['scope'] == SignOutScope.local.name,
          isTrue,
        );
      }
      await pumpEventQueue();
      await analytics.flushForTesting();
      final cancellations = rpc
          .where((row) => row['p_event'] == cancelled)
          .toList();
      if (!refuse) {
        expect(cancellations.length, 1);
        final row = cancellations.single;
        expect(
          row['p_level'] == 'warning' &&
              row['p_error_code'] == 'sync_auth_cancelled',
          isTrue,
        );
        expect(
          (row['p_fields'] as Map?)?.containsKey('stage') ?? false,
          isFalse,
        );
      }
      const marker = 'event=$degraded stage=$stage';
      final candidates = rpc
          .where(
            (row) =>
                row['p_event'] == degraded &&
                (row['p_fields'] as Map?)?['stage'] == stage,
          )
          .toList();
      expect(candidates.length, rotate ? 1 : 0);
      expect(
        lines.where((line) => line.contains(marker)).length,
        rotate ? 1 : 0,
      );
      if (!rotate) return;
      final row = candidates.single;
      expect(rpc.indexOf(cancellations.single) < rpc.indexOf(row), isTrue);
      expect(
        setEquals(row.keys.toSet(), {
          'p_app_version',
          'p_client_row_id',
          'p_device_id',
          'p_device_model',
          'p_error_code',
          'p_event',
          'p_fields',
          'p_level',
          'p_os_version',
          'p_session_id',
          'p_stack_digest',
        }),
        isTrue,
      );
      final fields = row['p_fields'] as Map;
      expect(
        mapEquals(fields, {
          'stage': stage,
          'trail': '$cancelled-0+$degraded-0',
        }),
        isTrue,
      );
      expect(
        row['p_level'] == 'warning' && row['p_error_code'] == 'unknown_sync',
        isTrue,
      );
      expect(row['p_session_id'] == logger.sessionId, isTrue);
      expect(
        row['p_client_row_id'] != null && row['p_device_id'] != null,
        isTrue,
      );
      expect(
        row['p_app_version'] == null &&
            row['p_device_model'] == null &&
            row['p_os_version'] == null,
        isTrue,
      );
      expect(
        RegExp(
          r'^[0-9a-f]{32}$',
        ).hasMatch(row['p_stack_digest'] as String? ?? ''),
        isTrue,
      );
      final ordered = lines
          .where(
            (line) =>
                line.contains('event=$cancelled') || line.contains(marker),
          )
          .toList();
      expect(ordered.length, 2);
      expect(
        ordered.first.contains(' WARNING [SYNC] event=$cancelled '),
        isTrue,
      );
      expect(
        ordered.first.contains('errorCode=sync_auth_cancelled') &&
            !ordered.first.contains('stage='),
        isTrue,
      );
      const tail = ' WARNING [SYNC] $marker errorType=ApplicationError';
      final suffix = logger.sessionId == null
          ? ''
          : ' session=${logger.sessionId}';
      final exact = RegExp('^\\[[^\\n]+\\]${RegExp.escape(tail + suffix)}\$');
      expect(exact.hasMatch(ordered.last), isTrue);
      if (sourceSentinel == null) return;
      expect(logger.sessionId != null, isTrue);
      final after = logger.getSessionStats();
      buckets.update('timeout', (count) => count + 1, ifAbsent: () => 1);
      expect(mapEquals(after['error_types'] as Map, buckets), isTrue);
      expect(
        after['uncoded_errors'] == (stats['uncoded_errors'] as int) + 1,
        isTrue,
      );
      final matchingCrumbs = crumbs
          .where((crumb) => crumb.$1 == degraded)
          .toList();
      expect(matchingCrumbs.length, 1);
      final (_, category, type, data) = matchingCrumbs.single;
      expect(
        category == 'app' &&
            type == 'default' &&
            mapEquals(data, {'stage': stage}),
        isTrue,
      );
      await logger.waitForPendingWrites();
      final outputs = <String>[
        debug.join('\n'),
        lines.join('\n'),
        await file.readAsString(),
      ];
      final previousPicker = FilePickerPlatform.instance;
      addTearDown(() => FilePickerPlatform.instance = previousPicker);
      for (final mode in LogExportMode.values) {
        final exported = File('${directory.path}/${mode.name}.log');
        FilePickerPlatform.instance = ExportPicker(exported.path);
        expect(await logger.exportLogsWithOutcome(mode: mode), isTrue);
        outputs.add(await exported.readAsString());
      }
      for (final output in outputs) {
        final rows = const LineSplitter().convert(output);
        final matches = rows.where((line) => line.contains(marker)).toList();
        expect(matches.length, 1);
        expect(matches.single == ordered.last, isTrue);
        final next = rows.indexOf(matches.single) + 1;
        expect(next < rows.length && rows[next].startsWith('  '), isFalse);
      }
      expect(
        [
          ...outputs,
          ...printed,
          crumbs.toString(),
          rpc.toString(),
        ].any((text) => text.contains(sourceSentinel)),
        isFalse,
      );
    },
    zoneSpecification: ZoneSpecification(
      print: (_, _, _, line) => printed.add(line),
    ),
  );
}

final class _Secrets implements SupabaseAuthSecretStore {
  final values = <String, String>{};
  final callbackJournalWrites = <String>[];
  Future<void> Function(String key, String value)? beforeWrite;
  Future<void> Function(String key)? beforeRead;
  @override
  Future<String?> read(String key) async {
    final captured = values[key];
    await beforeRead?.call(key);
    return captured;
  }

  @override
  Future<void> write(String key, String value) async {
    await beforeWrite?.call(key, value);
    values[key] = value;
    if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
      callbackJournalWrites.add(value);
    }
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

Map<String, dynamic> _user(String id) => {
  'id': id,
  'aud': 'authenticated',
  'role': 'authenticated',
  'email': '$id@fixture.invalid',
  'created_at': '2026-10-02T00:00:00Z',
  'app_metadata': <String, dynamic>{},
  'user_metadata': <String, dynamic>{},
};
Map<String, dynamic> _session(String id) => {
  'access_token': 'fixture-access-$id',
  'refresh_token': 'fixture-refresh-$id',
  'token_type': 'bearer',
  'expires_in': 3600,
  'user': _user(id),
};

/// A Supabase-shaped access token. A refresh rotates the token, while its
/// `session_id` claim keeps naming the same server session.
String _accessJwt(String id, {required String session, required int issue}) {
  String part(Object value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  return [
    part({'alg': 'HS256', 'typ': 'JWT'}),
    part({'sub': id, 'session_id': session, 'iat': issue}),
    part('fixture-signature'),
  ].join('.');
}

final class _SdkFixture {
  _SdkFixture({_Secrets? secrets}) : secrets = secrets ?? _Secrets();
  final _Secrets secrets;
  final departures = AuthDepartureCoordinator();
  final requests = <http.Request>[];
  final launched = Completer<void>();
  final tokenEntered = Completer<void>();
  final recoverEntered = Completer<void>();
  final profileEntered = Completer<void>();
  final bootstrapEntered = Completer<void>();
  final replacementEventEntered = Completer<void>();
  final replacementEventDelivered = Completer<void>();
  final replacementOriginDelivered = Completer<void>();
  final updateEntered = Completer<void>();
  late final SecureSupabaseAuthStorage storage;
  late final SupabaseClient client;
  late final OwnedAuthCallbacks callbacks;
  late SyncAuthService service;
  StreamSubscription<AuthState>? persistence;
  StreamSubscription<AuthState>? callbackEvents;
  final retirementFailures = <Object>[];
  final pendingWrites = <Future<void>>{};
  String? partition = 'origin';
  bool partitionReady = true;
  bool failProfile = false;
  bool malformedProfile = false;
  int bootstrapBusyResponses = 0;
  bool rotateAccessTokens = false;
  // Another value models the SDK holding a different session of the user;
  // null, an access token without a readable session claim.
  String? refreshServerSession = 'fixture-session-candidate';
  int accessTokenIssues = 0;
  String? failNextRebuildOf;
  final ownerAdmissionWaits = <Duration>[];
  final effects = <String>[];
  bool changeUpdatedUserSnapshot = false;
  Future<void>? tokenRelease;
  Future<void>? recoverRelease;
  Future<void>? profileRelease;
  Future<void>? bootstrapRelease;
  Future<void>? replacementEventRelease;
  Future<void>? updateRelease;
  Future<bool> Function(Uri)? launch;
  Duration oauthTimeout = const Duration(minutes: 5);
  int launchCount = 0;
  Duration launchTimeout = const Duration(seconds: 10);
  DateTime Function()? callbackClock;
  bool? useLoopback = false;
  bool freshInstall = false;
  bool rejectHeldRefresh = false;
  String? unreadableRefreshToken;
  final logoutCallers = <bool>[];
  Uri? authorizeUri;
  String? expectedPkceChallenge;
  bool rejectExchange = false;
  String? exchangeRejectionCode;
  Future<bool> Function(String?, bool Function())? activate;

  int get exchanges =>
      requests.where((r) => r.url.path == '/auth/v1/token').length;
  int get passwordUpdates => requests
      .where((r) => r.url.path == '/auth/v1/user' && r.method == 'PUT')
      .length;
  int get bootstrapAttempts => requests
      .where(
        (r) =>
            r.url.path == '/rest/v1/rpc/bootstrap_sync_ciphertext_session_v4',
      )
      .length;
  List<String?> get logoutBearers => requests
      .where((r) => r.url.path == '/auth/v1/logout')
      .map((r) => r.headers['Authorization'])
      .toList();

  Uri callbackUri(String address) {
    final redirect =
        requests
            .where((r) => r.url.path == '/auth/v1/recover')
            .lastOrNull
            ?.url
            .queryParameters['redirect_to'] ??
        authorizeUri?.queryParameters['redirect_to'];
    final state = redirect == null
        ? null
        : Uri.parse(redirect).queryParameters['state'];
    final uri = Uri.parse(address);
    return state == null
        ? uri
        : uri.replace(query: '${uri.query}&state=$state');
  }

  Future<void> initialize() async {
    storage = SecureSupabaseAuthStorage(
      legacySessionKey: 'fixture-auth',
      secretStore: secrets,
      clock: callbackClock,
    );
    await storage.initialize();
    final transport = SupabasePublicKeyClient(
      SupabasePublicKey('fixture-anon'),
      MockClient((request) async {
        requests.add(request);
        final path = request.url.path;
        if (path.endsWith('/logout')) {
          logoutCallers.add(
            StackTrace.current.toString().contains('GoTrueClient._signOut'),
          );
        }
        if (path == '/auth/v1/token') {
          if (request.url.queryParameters['grant_type'] == 'refresh_token') {
            if (rejectHeldRefresh) {
              return _json(request, {'msg': 'Rejected'}, status: 400);
            }
            return _json(request, candidateSession(refreshed: true));
          }
          if (request.url.queryParameters['grant_type'] == 'password') {
            return _json(request, _session('candidate'));
          }
          expect(request.url.queryParameters['grant_type'], 'pkce');
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['code_verifier'], isA<String>());
          final verifier = body['code_verifier'] as String;
          final challenge = base64UrlEncode(
            sha256.convert(ascii.encode(verifier)).bytes,
          ).replaceAll('=', '');
          final recovery = requests.where(
            (r) => r.url.path == '/auth/v1/recover',
          );
          final sentChallenge =
              expectedPkceChallenge ??
              (recovery.isNotEmpty
                  ? (jsonDecode(recovery.last.body) as Map)['code_challenge']
                  : authorizeUri!.queryParameters['code_challenge']);
          expect(challenge, sentChallenge);
          if (recovery.isEmpty && expectedPkceChallenge == null) {
            expect(
              authorizeUri!.queryParameters['code_challenge_method'],
              's256',
            );
          }
          if (!tokenEntered.isCompleted) tokenEntered.complete();
          await tokenRelease;
          if (exchangeRejectionCode case final code?) {
            return http.Response(
              jsonEncode({'code': code, 'msg': 'private-canary'}),
              400,
              headers: {
                'content-type': 'application/json',
                'x-supabase-api-version': '2024-01-01',
              },
              request: request,
            );
          }
          if (rejectExchange) {
            return _json(request, {
              'error': 'invalid_grant',
              'error_description': 'private-canary',
            }, status: 400);
          }
          return _json(request, candidateSession());
        }
        if (path == '/auth/v1/recover') {
          if (!recoverEntered.isCompleted) recoverEntered.complete();
          await recoverRelease;
          return _json(request, <String, dynamic>{});
        }
        if (path == '/auth/v1/user' && request.method == 'PUT') {
          if (!updateEntered.isCompleted) updateEntered.complete();
          await updateRelease;
          final updated = _user('candidate');
          if (changeUpdatedUserSnapshot) {
            updated['user_metadata'] = {'fixture_password_revision': 1};
          }
          return _json(request, updated);
        }
        if (path == '/auth/v1/logout') {
          return _json(request, <String, dynamic>{});
        }
        if (path == '/rest/v1/rpc/bootstrap_sync_ciphertext_session_v4') {
          if (!bootstrapEntered.isCompleted) bootstrapEntered.complete();
          await bootstrapRelease;
          effects.add('bootstrap');
          if (bootstrapBusyResponses > 0) {
            bootstrapBusyResponses--;
            return _json(request, {
              'code': '55P03',
              'message': 'sync_owner_busy',
              'details': null,
              'hint': null,
            }, status: 500);
          }
          return _json(request, 'ok');
        }
        if (path == '/rest/v1/rpc/is_own_sync_encryption_reset_pending') {
          return _json(request, false);
        }
        if (path == '/rest/v1/user_sync_profiles') {
          if (!profileEntered.isCompleted) profileEntered.complete();
          await profileRelease;
          effects.add('profile');
          if (failProfile) {
            return _json(request, {
              'message': 'fixture-profile-unavailable',
            }, status: 503);
          }
          return _json(request, {
            'id': 'candidate',
            'encryption_salt': malformedProfile ? 42 : 'fixture-salt',
            'is_deleted': false,
            'reset_generation': 0,
          });
        }
        throw StateError(
          'Unexpected fixture SDK operation ${request.method} $path',
        );
      }),
    );
    client = SupabaseClient(
      'https://fixture.invalid',
      'fixture-anon',
      authOptions: AuthClientOptions(
        autoRefreshToken: false,
        authFlowType: AuthFlowType.pkce,
        pkceAsyncStorage: storage,
      ),
      httpClient: transport,
    );
    registerSupabaseAuthTransport(client, transport);
    if (freshInstall) {
      partition = null;
    } else {
      await client.auth.setInitialSession(
        await storage.accessToken() ?? jsonEncode(_session('origin')),
      );
      final prior = client.auth.currentSession;
      if (prior == null) throw StateError('Fixture origin missing');
      await storage.persistSession(jsonEncode(prior.toJson()));
    }
    persistence = client.auth.onAuthStateChange.listen((state) {
      final session = state.session;
      final work = session == null
          ? storage.removePersistedSession()
          : storage.persistSession(jsonEncode(session.toJson()));
      pendingWrites.add(work);
      unawaited(
        work.whenComplete(() {
          pendingWrites.remove(work);
        }),
      );
    });
    callbacks = OwnedAuthCallbacks(
      storage: storage,
      currentUserId: () => partition,
      clock: storage.authCallbackNow,
      currentSessionDigest: () {
        final session = client.auth.currentSession;
        return session == null
            ? null
            : sha256
                  .convert(utf8.encode(jsonEncode(session.toJson())))
                  .toString();
      },
      hasRecoveryAdoptionProof: (id) =>
          partitionReady &&
          partition == id &&
          client.auth.currentUser?.id == id,
      coldRecoveryHandler: (intent, code) =>
          service.handleOwnedPasswordRecovery(intent, code),
    );
    callbackEvents = client.auth.onAuthStateChange.listen((state) {
      if (state.event == AuthChangeEvent.tokenRefreshed ||
          state.event == AuthChangeEvent.signedOut ||
          state.event == AuthChangeEvent.signedIn) {
        unawaited(
          callbacks.invalidateRecoveryAuthority().catchError((Object error) {
            retirementFailures.add(error);
          }),
        );
      }
    });
    service = buildService();
  }

  Map<String, dynamic> candidateSession({bool refreshed = false}) {
    final session = _session('candidate');
    if (refreshed) {
      session['refresh_token'] = 'fixture-refresh-candidate-rotated';
    }
    if (rotateAccessTokens) {
      final server = refreshed
          ? refreshServerSession
          : 'fixture-session-candidate';
      session['access_token'] = server == null
          ? 'fixture-access-candidate-opaque'
          : _accessJwt(
              'candidate',
              session: server,
              issue: ++accessTokenIssues,
            );
    }
    if (refreshed && unreadableRefreshToken != null) {
      session['access_token'] = unreadableRefreshToken;
    }
    return session;
  }

  SyncAuthService buildService() {
    final local = MockSecureStorageService();
    final values = <String, String>{};
    when(
      () => local.read(any()),
    ).thenAnswer((i) async => values[i.positionalArguments.first]);
    when(() => local.write(any(), any())).thenAnswer((i) async {
      values[i.positionalArguments.first as String] =
          i.positionalArguments[1] as String;
    });
    when(() => local.delete(any())).thenAnswer((i) async {
      values.remove(i.positionalArguments.first);
    });
    return SyncAuthService(
      supabaseClient: client,
      secureStorage: local,
      ownedAuthCallbacks: callbacks,
      authCallbackStorage: storage,
      authCallbackClock: storage.authCallbackNow,
      accountReplacementCoordinator: departures,
      prepareReversibleAuthDeparture: departures.prepareReversible,
      useDesktopGoogleSignIn: true,
      useLoopbackAuth: useLoopback,
      desktopOAuthTimeout: oauthTimeout,
      desktopBrowserLaunchTimeout: launchTimeout,
      accountReplacementAuthEvents: replacementEventRelease == null
          ? null
          : client.auth.onAuthStateChange
                .asyncMap((state) async {
                  if (state.event == AuthChangeEvent.signedIn &&
                      state.session?.user.id == 'candidate') {
                    if (!replacementEventEntered.isCompleted) {
                      replacementEventEntered.complete();
                    }
                    await replacementEventRelease;
                  }
                  return state;
                })
                .map((state) {
                  if (state.event == AuthChangeEvent.initialSession &&
                      state.session?.user.id == 'origin' &&
                      !replacementOriginDelivered.isCompleted) {
                    replacementOriginDelivered.complete();
                  }
                  if (state.event == AuthChangeEvent.signedIn &&
                      state.session?.user.id == 'candidate' &&
                      !replacementEventDelivered.isCompleted) {
                    replacementEventDelivered.complete();
                  }
                  return state;
                }),
      deviceSessionProbe: () async => true,
      deviceRegistration: () async {},
      waitForOwnerAdmissionRetry: (delay) async =>
          ownerAdmissionWaits.add(delay),
      launchAuthBrowser: (uri) async {
        launchCount++;
        authorizeUri = uri;
        if (!launched.isCompleted) launched.complete();
        return launch == null ? true : launch!(uri);
      },
      activateLocalDataIdentityWithAuthority: (id, {required isCurrent}) async {
        if (!isCurrent()) return false;
        final custom = activate;
        if (custom != null) return custom(id, isCurrent);
        partition = id;
        return isCurrent();
      },
    );
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    await service.dispose();
    await callbackEvents?.cancel();
    await callbacks.dispose();
    expect(retirementFailures, isEmpty);
    await persistence?.cancel();
    await Future.wait(pendingWrites.toList(growable: false));
    await client.dispose();
  }
}

http.Response _json(http.Request request, Object? value, {int status = 200}) =>
    http.Response(
      jsonEncode(value),
      status,
      headers: {'content-type': 'application/json'},
      request: request,
    );
Future<void> _turn() => Future<void>.delayed(Duration.zero);
const _candidateBearer = 'fixture-access-candidate';
const _originBearer = 'fixture-access-origin';

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final platform in [
    TargetPlatform.windows,
    TargetPlatform.linux,
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    test(
      '${platform.name} selects Google transport and HTTPS recovery',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final logs = captureServiceFailureLogs();
        final fixture = _SdkFixture()
          ..useLoopback = null
          ..launch = (_) async => false;
        await fixture.initialize();
        addTearDown(fixture.close);
        final loopback =
            platform == TargetPlatform.windows ||
            platform == TargetPlatform.linux;
        expect(
          logs,
          contains(
            allOf(
              contains('stage=callback_transport'),
              contains('loopback=$loopback'),
            ),
          ),
        );
        await fixture.service.signInWithGoogle();
        final redirect = Uri.parse(
          fixture.authorizeUri!.queryParameters['redirect_to']!,
        );
        expect(redirect.scheme, loopback ? 'http' : 'unboundchat');
        if (loopback) expect(redirect.host, '127.0.0.1');
        expect(
          await fixture.service.sendPasswordResetEmail(
            'fixture@fixture.invalid',
          ),
          isTrue,
        );
        final post = fixture.requests.singleWhere(
          (r) => r.url.path == '/auth/v1/recover',
        );
        final recovery = Uri.parse(post.url.queryParameters['redirect_to']!);
        expect(recovery.origin, 'https://unboundchat.net');
        expect(recovery.path, '/auth-callback/');
        expect(recovery.queryParameters['state'], matches(r'^[a-f0-9]{64}$'));
      },
    );
  }

  for (final reject in [false, true]) {
    test(
      'Windows ${reject ? 'exchange rejection' : 'callback timeout'} ends in error',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final logs = captureServiceFailureLogs();
        final fixture = _SdkFixture()
          ..useLoopback = null
          ..freshInstall = true
          ..rejectExchange = reject
          ..oauthTimeout = const Duration(milliseconds: 500);
        await fixture.initialize();
        addTearDown(fixture.close);
        final flow = fixture.service.signInWithGoogle();
        await fixture.launched.future;
        final redirect = Uri.parse(
          fixture.authorizeUri!.queryParameters['redirect_to']!,
        );
        expect(redirect.scheme, 'http');
        if (reject) {
          await _loopbackGet(
            redirect.replace(query: '${redirect.query}&code=fixture-rejected'),
          );
        }
        final result = await flow.timeout(const Duration(seconds: 2));
        expect(result.success, isFalse);
        if (!reject) expect(result.errorCode, 'sync_auth_callback_timed_out');
        expect(fixture.service.currentState, SyncAuthState.error);
        expect(fixture.exchanges, reject ? 1 : 0);
        expect(fixture.client.auth.currentSession, isNull);
        expect(fixture.partition, isNull);
        expect(
          logs,
          contains(
            allOf(
              contains(
                'event=sync.authentication.${reject ? 'failed' : 'timed_out'}',
              ),
              contains('stage=${reject ? 'code_exchange' : 'callback_wait'}'),
              contains(
                'errorCode=sync_auth_${reject ? 'exchange_failed' : 'callback_timed_out'}',
              ),
              contains('elapsedMs='),
            ),
          ),
        );
        await expectLater(
          _loopbackGet(redirect),
          throwsA(isA<http.ClientException>()),
        );
        expect(logs.join(), isNot(contains('private-canary')));
        expect(logs.join(), isNot(contains(redirect.toString())));
      },
    );
  }

  for (final failure in [
    (channel: 'KeyringLocked', code: 'sync_auth_keyring_locked'),
    (channel: 'KeyringUnavailable', code: 'sync_auth_keyring_unavailable'),
    (channel: 'StorageError', code: 'sync_auth_secure_storage_failed'),
    (channel: 'private-canary', code: 'sync_auth_unexpected_exception'),
  ]) {
    test('Linux Google preparation preserves ${failure.channel}', () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()
        ..freshInstall = true
        ..useLoopback = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      fixture.secrets.beforeRead = (_) async => throw PlatformException(
        code: failure.channel,
        message: 'private-canary',
        details: 'private-canary',
      );

      final result = await fixture.service.signInWithGoogle();
      expect(result.success, isFalse);
      expect(result.errorCode, failure.code);
      expect(fixture.launchCount, 0);
      expect(fixture.client.auth.currentSession, isNull);
      expect(fixture.partition, isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.failed'),
            contains('errorCode=${failure.code}'),
            contains('providerCode='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-canary')));

      // Failed persistence keeps callback admission closed. A clean bootstrap
      // after restoring the keyring must be able to launch again.
      fixture.secrets.beforeRead = null;
      final reopened = _SdkFixture()
        ..freshInstall = true
        ..useLoopback = true
        ..launch = (_) async => false;
      await reopened.initialize();
      addTearDown(reopened.close);
      expect(
        (await reopened.service.signInWithGoogle()).errorCode,
        'sync_auth_launch_failed',
      );
    });
  }

  for (final label in ['P', 'N']) {
    test(
      'held unreadable rotation preserves the RPC envelope $label',
      () => _heldCandidate(fresh: label == 'N'),
    );
    test(
      'held HTTP 400 clears the candidate before rollback $label',
      () => _heldCandidate(fresh: label == 'N', reject: true),
    );
    test(
      'held profile refusal preserves the candidate until rollback $label',
      () => _heldCandidate(fresh: label == 'N', refuse: true),
    );
  }
  test('candidate warning preserves safe detail in every sink', () {
    final sourceSentinel = ['unrendered', 'candidate', 'fragment'].join('_');
    String part(String text) =>
        base64Url.encode(utf8.encode(text)).replaceAll('=', '');
    final malformedToken = [
      part('{"alg":"HS256","typ":"JWT"}'),
      part('{$sourceSentinel timeout'),
      part('probe'),
    ].join('.');
    return _heldCandidate(
      sourceSentinel: sourceSentinel,
      malformedToken: malformedToken,
    );
  });

  test(
    'custom-scheme callback signs in from fresh guest storage with owned PKCE',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()
        ..freshInstall = true
        ..oauthTimeout = const Duration(seconds: 3);
      await fixture.initialize();
      addTearDown(fixture.close);
      expect(fixture.client.auth.currentSession, isNull);
      expect(await fixture.storage.accessToken(), isNull);
      expect(fixture.secrets.values, isEmpty);
      expect(fixture.partition, isNull);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(redirect.scheme, 'unboundchat');
      expect(redirect.host, 'auth-callback');
      expect(
        await fixture.callbacks.observe(
          redirect.replace(
            queryParameters: {'state': 'wrong', 'code': 'private-canary'},
          ),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
      expect(fixture.exchanges, 0);
      expect(await fixture.storage.accessToken(), isNull);
      expect(
        await fixture.callbacks.observe(
          redirect.replace(query: '${redirect.query}&code=fixture-fresh'),
        ),
        OwnedAuthCallbackDisposition.completed,
      );
      expect((await flow).success, isTrue);
      expect(fixture.exchanges, 1);
      expect(fixture.partition, 'candidate');
      expect(fixture.client.auth.currentUser?.id, 'candidate');
      expect(
        jsonDecode((await fixture.storage.accessToken())!)['user']['id'],
        'candidate',
      );
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.blocked'),
            contains('stage=callback_transport'),
            contains('errorCode='),
          ),
        ),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.ok'),
            contains('stage=code_exchange'),
            contains('elapsedMs='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-canary')));
      expect(logs.join(), isNot(contains('fixture-fresh')));
      expect(logs.join(), isNot(contains('fixture-access-candidate')));
    },
  );

  test(
    'Windows loopback state gates one PKCE exchange and retires listener',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()
        ..useLoopback = null
        ..freshInstall = true
        ..oauthTimeout = const Duration(seconds: 3);
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(redirect.host, '127.0.0.1');
      expect(redirect.port, greaterThan(0));
      expect(redirect.path, '/auth-callback');
      final invalid = await _loopbackGet(
        redirect.replace(
          queryParameters: {
            'state': 'private-canary',
            'code': 'fixture-loopback',
          },
        ),
      );
      expect(invalid.statusCode, 400);
      expect(fixture.exchanges, 0);
      final response = await _loopbackGet(
        redirect.replace(
          queryParameters: {
            ...redirect.queryParameters,
            'code': 'fixture-loopback',
          },
        ),
      );
      expect(response.statusCode, 200);
      expect(response.body, 'Continue in UnboundChat');
      expect(response.headers['cache-control'], 'no-store');
      expect((await flow).success, isTrue);
      expect(fixture.service.currentState, SyncAuthState.authenticated);
      expect(fixture.partition, 'candidate');
      expect(fixture.client.auth.currentUser?.id, 'candidate');
      expect(
        jsonDecode((await fixture.storage.accessToken())!)['user']['id'],
        'candidate',
      );
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(fixture.exchanges, 1);
      await expectLater(
        _loopbackGet(redirect),
        throwsA(isA<http.ClientException>()),
      );
      for (final stage in [
        'listener_bound',
        'browser_launch',
        'listener_received',
        'listener_closed',
        'code_exchange',
      ]) {
        expect(
          logs,
          contains(allOf(contains('stage=$stage'), contains('elapsedMs='))),
        );
      }
      expect(logs.join(), isNot(contains('private-canary')));
      expect(logs.join(), isNot(contains('fixture-loopback')));
      expect(logs.join(), isNot(contains(redirect.toString())));
    },
  );

  test(
    'password reset unavailable callback storage retains an error code',
    () async {
      final fixture = _SdkFixture();
      await fixture.initialize();
      addTearDown(fixture.close);
      await fixture.service.dispose();
      fixture.service = SyncAuthService(
        supabaseClient: fixture.client,
        secureStorage: MockSecureStorageService(),
        ownedAuthCallbacks: fixture.callbacks,
      );
      final logs = captureServiceFailureLogs();
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isFalse,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.password_reset.failed'),
            contains('stage=callback_owner'),
            contains('errorCode=sync_auth_listener_failed'),
            contains('failureType='),
            contains('elapsedMs='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('fixture@fixture.invalid')));
    },
  );

  test('Linux reset keeps a restart-capable route and exact state', () async {
    final logs = captureServiceFailureLogs();
    final fixture = _SdkFixture()..useLoopback = true;
    await fixture.initialize();
    addTearDown(fixture.close);
    expect(
      await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
      isTrue,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.started'),
          contains('stage=recovery_transport'),
          contains('loopback=false'),
          contains('operationId='),
        ),
      ),
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.ok'),
          contains('stage=recovery_transport'),
          contains('elapsedMs='),
          contains('operationId='),
        ),
      ),
    );
    final post = fixture.requests.singleWhere(
      (r) => r.url.path == '/auth/v1/recover',
    );
    final redirect = Uri.parse(post.url.queryParameters['redirect_to']!);
    expect(redirect.origin, 'https://unboundchat.net');
    expect(redirect.path, '/auth-callback/');
    expect(
      redirect.queryParameters['state'],
      matches(RegExp(r'^[a-f0-9]{64}$')),
    );
    await fixture.close();
    final restarted = _SdkFixture(secrets: fixture.secrets)
      ..useLoopback = true
      ..expectedPkceChallenge =
          (jsonDecode(post.body) as Map)['code_challenge'] as String;
    await restarted.initialize();
    addTearDown(restarted.close);
    await restarted.callbacks.recover();
    for (final query in [
      'code=private-canary',
      'error=access_denied',
      'state=wrong&error=access_denied',
    ]) {
      expect(
        await restarted.callbacks.observe(
          Uri.parse('unboundchat://auth-callback?$query'),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
    }
    final handoff = Uri(
      scheme: 'unboundchat',
      host: 'auth-callback',
      queryParameters: {
        ...redirect.queryParameters,
        'code': 'fixture-cold-reset',
      },
    );
    expect(
      await restarted.callbacks.observe(handoff),
      OwnedAuthCallbackDisposition.recoveryReady,
    );
    expect(restarted.exchanges, 1);
    expect(restarted.service.capturePasswordRecoveryAuthority(), isNotNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.blocked'),
          contains('stage=callback_transport'),
          contains('errorCode='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-canary')));
  });

  test(
    'Linux failed browser closes listener and releases pending callback',
    () async {
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..launch = (_) async => false;
      await fixture.initialize();
      addTearDown(fixture.close);
      final result = await fixture.service.signInWithGoogle();
      expect(result.errorCode, 'sync_auth_launch_failed');
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      await expectLater(
        _loopbackGet(redirect),
        throwsA(isA<http.ClientException>()),
      );
      expect(await fixture.storage.readCallbackIntent(), isNull);
    },
  );

  test('browser dispatch exposes only a sanitized error type', () async {
    const sentinel =
        'https://private-browser-canary.invalid/authorize?state=secret';
    final logs = captureServiceFailureLogs();
    final breadcrumbs = <Object?>[];
    final crashCalls = <Object>[];
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      breadcrumbs.addAll([event, data]);
    });
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    Future<bool> launch(Uri _) async =>
        throw PlatformException(code: 'launch_failed', message: sentinel);
    final browser = SyncAuthBrowser(
      replacementOperation: () => null,
      launchAuthBrowser: launch,
      desktopBrowserLaunchTimeout: const Duration(seconds: 30),
    );
    final fixture = _SdkFixture()
      ..useLoopback = true
      ..launch = launch;
    await fixture.initialize();
    addTearDown(fixture.close);
    try {
      final outcome = await fixture.service.signInWithGoogle();
      expect(outcome.errorCode, 'sync_auth_launch_failed');
      expect(outcome.error, isNot(contains(sentinel)));
    } on Exception catch (error) {
      crashCalls.add(error);
      rethrow;
    }
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.failed'),
          contains('stage=browser_dispatch'),
          contains('errorRuntimeType=ApplicationError'),
        ),
      ),
    );
    expect(logs.join(), isNot(contains(sentinel)));
    expect(breadcrumbs.join(), isNot(contains(sentinel)));
    expect(
      crashCalls,
      isEmpty,
      reason: 'no raw exception may cross the browser seam',
    );
    expect(browser.openAuthBrowser, isA<_OpenAuthBrowser>());
  });

  for (final reason in ['launch_refused', 'dispatch_error']) {
    test('Linux offers a live fallback for $reason', () async {
      final logs = captureServiceFailureLogs();
      final heldExchange = Completer<void>();
      const dispatchCanary =
          'https://private-dispatch-canary.invalid/authorize';
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..tokenRelease = heldExchange.future
        ..launch = (_) async {
          if (reason == 'dispatch_error') {
            throw PlatformException(
              code: 'launch_failed',
              message: dispatchCanary,
            );
          }
          return false;
        };
      await fixture.initialize();
      addTearDown(fixture.close);
      final fallback = Completer<AuthBrowserFallbackAction>();
      final writes = <String>[];
      final request = AuthBrowserFallbackRequest(
        onFallback: fallback.complete,
        onBrowserOpened: () => fail('Browser was not opened'),
        writeClipboard: (data, _) async {
          writes.add(data.text!);
          return true;
        },
      );
      final flow = request.run(fixture.service.signInWithGoogle);
      final action = await Future.any([
        fallback.future,
        flow.then((result) => fail('Sign-in ended early: ${result.errorCode}')),
      ]);
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.copied,
      );
      expect(writes, [fixture.authorizeUri.toString()]);
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      final callback = _loopbackGet(
        redirect.replace(query: '${redirect.query}&code=fixture-fallback'),
      );
      await fixture.tokenEntered.future;
      try {
        expect(
          await action.copyPendingSignInLink(),
          AuthBrowserCopyResult.notLive,
        );
        _expectBrowserUrlPrivate(fixture, fixture.authorizeUri!);
      } finally {
        heldExchange.complete();
        await callback;
      }
      expect((await flow).success, isTrue);
      expect(fixture.exchanges, 1);
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.notLive,
      );
      expect(writes, hasLength(1));
      _expectBrowserUrlPrivate(fixture, fixture.authorizeUri!);
      expect(
        logs.where(
          (line) => line.contains('event=auth.browser_fallback.degraded'),
        ),
        [
          allOf(
            contains('reason=$reason'),
            contains('operationId='),
            contains('errorCode=sync_auth_launch_failed'),
            contains('errorRuntimeType='),
            contains('fallbackOffered=true'),
          ),
        ],
      );
      for (final value in [
        fixture.authorizeUri.toString(),
        fixture.authorizeUri!.host,
        fixture.authorizeUri!.queryParameters['code_challenge']!,
        redirect.queryParameters['state']!,
        dispatchCanary,
      ]) {
        expect(logs.join(), isNot(contains(value)));
      }
    });
  }

  test(
    'fallback acknowledgement and expiry use the original deadlines',
    () async {
      final logs = captureServiceFailureLogs();
      final deadline = ControlledDeadlineClock();
      var now = DateTime.utc(2026);
      final acknowledgement = Completer<bool>();
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..callbackClock = (() => now)
        ..launch = (_) => acknowledgement.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final harness = _BrowserFallbackHarness();
      final flow = deadline.run(
        () => harness.request.run(fixture.service.signInWithGoogle),
      );
      await fixture.launched.future;
      void elapse(Duration duration) {
        now = now.add(duration);
        deadline.elapse(duration);
      }

      elapse(const Duration(seconds: 9));
      expect(harness.offered.isCompleted, isFalse);
      elapse(const Duration(seconds: 1));
      final action = await harness.action(flow);
      expect(action.unconfirmed, isTrue);
      acknowledgement.complete(true);
      elapse(const Duration(minutes: 4, seconds: 49));
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.copied,
      );
      elapse(const Duration(seconds: 1));
      expect((await flow).errorCode, 'sync_auth_callback_timed_out');
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.notLive,
      );
      expect(harness.writes, hasLength(1));
      expect(harness.opened, 0);
      _expectBrowserUrlPrivate(fixture, fixture.authorizeUri!);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        logs.where(
          (line) => line.contains('event=auth.browser_fallback.degraded'),
        ),
        [
          allOf(
            contains('reason=acknowledgement_timeout'),
            contains('errorCode=sync_auth_launch_timed_out'),
            contains('launchOutcome=timed_out'),
          ),
        ],
      );
      expect(
        logs,
        contains(
          allOf(
            contains('auth.browser_fallback.observed'),
            contains('endedBy=expired'),
          ),
        ),
      );
    },
  );

  test(
    'Linux offers the unconfirmed link when an opened browser sends no callback',
    () async {
      final logs = captureServiceFailureLogs();
      final opened = await _OpenedLaunch.start();
      final harness = opened.harness;
      final fixture = opened.fixture;
      opened.elapse(const Duration(seconds: 9));
      expect(harness.offered.isCompleted, isFalse);
      opened.elapse(const Duration(seconds: 1));
      expect(harness.offered.isCompleted, isTrue);
      final action = await harness.action(opened.flow);
      expect(action.unconfirmed, isTrue);
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.copied,
      );
      expect(harness.writes, [fixture.authorizeUri.toString()]);
      await opened.sendCallback();
      expect((await opened.flow).success, isTrue);
      expect(fixture.exchanges, 1);
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.notLive,
      );
      expect(harness.writes, hasLength(1));
      expect(harness.opened, 1);
      expect(
        logs.where(
          (line) => line.contains('event=auth.browser_fallback.degraded'),
        ),
        [
          allOf(
            contains('reason=callback_not_seen'),
            contains('launchOutcome=opened'),
            contains('fallbackOffered=true'),
            contains('operationId='),
            isNot(contains('errorCode=')),
            isNot(contains('errorRuntimeType=')),
          ),
        ],
      );
      expect(
        logs,
        contains(
          allOf(
            contains('auth.browser_fallback.observed'),
            contains('endedBy=completed'),
          ),
        ),
      );
      _expectBrowserUrlPrivate(fixture, fixture.authorizeUri!);
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      for (final value in [
        fixture.authorizeUri.toString(),
        fixture.authorizeUri!.host,
        fixture.authorizeUri!.queryParameters['code_challenge']!,
        redirect.queryParameters['state']!,
      ]) {
        expect(logs.join(), isNot(contains(value)));
      }
    },
  );

  test('an opened browser whose callback lands first offers nothing', () async {
    final logs = captureServiceFailureLogs();
    final opened = await _OpenedLaunch.start();
    opened.elapse(const Duration(seconds: 5));
    await opened.sendCallback();
    expect((await opened.flow).success, isTrue);
    opened.elapse(const Duration(seconds: 10));
    await pumpEventQueue();
    expect(opened.harness.offered.isCompleted, isFalse);
    expect(opened.fixture.exchanges, 1);
    expect(
      logs.where((line) => line.contains('event=auth.browser_fallback.')),
      isEmpty,
    );
  });

  test('closing an opened sign-in before the grace offers nothing', () async {
    final logs = captureServiceFailureLogs();
    final opened = await _OpenedLaunch.start();
    opened.elapse(const Duration(seconds: 5));
    opened.harness.request.close();
    expect((await opened.flow).errorCode, 'sync_auth_cancelled');
    opened.elapse(const Duration(seconds: 10));
    await pumpEventQueue();
    expect(opened.harness.offered.isCompleted, isFalse);
    expect(await opened.fixture.storage.readCallbackIntent(), isNull);
    expect(
      logs.where((line) => line.contains('event=auth.browser_fallback.')),
      isEmpty,
    );
  });

  test(
    'a callback exchange running at the opened grace offers nothing',
    () async {
      final release = Completer<void>();
      final opened = await _OpenedLaunch.start(tokenRelease: release.future);
      opened.elapse(const Duration(seconds: 5));
      final callback = opened.sendCallback();
      await opened.fixture.tokenEntered.future;
      try {
        opened.elapse(const Duration(seconds: 10));
        await pumpEventQueue();
        expect(opened.harness.offered.isCompleted, isFalse);
      } finally {
        release.complete();
        await callback;
      }
      expect((await opened.flow).success, isTrue);
      expect(opened.harness.offered.isCompleted, isFalse);
    },
  );

  test('a custom-scheme opened launch keeps no link offer', () async {
    final opened = await _OpenedLaunch.start(loopback: false);
    opened.elapse(const Duration(seconds: 10));
    await pumpEventQueue();
    expect(opened.harness.offered.isCompleted, isFalse);
    expect(opened.harness.opened, 0);
    opened.elapse(const Duration(minutes: 5));
    expect((await opened.flow).errorCode, 'sync_auth_callback_timed_out');
    expect(opened.harness.offered.isCompleted, isFalse);
  });

  test(
    'an unconfirmed link offered after opened expires with the sign-in',
    () async {
      final logs = captureServiceFailureLogs();
      final opened = await _OpenedLaunch.start();
      opened.elapse(const Duration(seconds: 10));
      expect(opened.harness.offered.isCompleted, isTrue);
      final action = await opened.harness.action(opened.flow);
      opened.elapse(const Duration(minutes: 4, seconds: 49));
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.copied,
      );
      opened.elapse(const Duration(seconds: 1));
      expect((await opened.flow).errorCode, 'sync_auth_callback_timed_out');
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.notLive,
      );
      expect(opened.harness.writes, hasLength(1));
      expect(await opened.fixture.storage.readCallbackIntent(), isNull);
      expect(
        logs.where(
          (line) => line.contains('event=auth.browser_fallback.degraded'),
        ),
        hasLength(1),
      );
      expect(
        logs,
        contains(
          allOf(
            contains('auth.browser_fallback.observed'),
            contains('endedBy=expired'),
          ),
        ),
      );
      _expectBrowserUrlPrivate(opened.fixture, opened.fixture.authorizeUri!);
    },
  );

  test(
    'a provider refusal after the link offer ends the fallback as refused',
    () async {
      final logs = captureServiceFailureLogs();
      final opened = await _OpenedLaunch.start();
      opened.elapse(const Duration(seconds: 10));
      expect(opened.harness.offered.isCompleted, isTrue);
      final redirect = Uri.parse(
        opened.fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(
        (await _loopbackGet(
          redirect.replace(query: '${redirect.query}&error=server_error'),
        )).statusCode,
        200,
      );
      expect((await opened.flow).errorCode, 'sync_auth_callback_rejected');
      expect(opened.fixture.exchanges, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=callback_dispatch'),
            contains('outcome=refused'),
            contains('errorCode=sync_auth_callback_rejected'),
          ),
        ),
      );
      expect(
        logs.where(
          (line) => line.contains('event=auth.browser_fallback.observed'),
        ),
        [contains('endedBy=refused')],
      );
    },
  );

  test(
    'cancelling a fallback retires its journal and disables its handle',
    () async {
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..launch = (_) async => false;
      await fixture.initialize();
      addTearDown(fixture.close);
      final harness = _BrowserFallbackHarness();
      final flow = harness.request.run(fixture.service.signInWithGoogle);
      final action = await harness.action(flow);
      harness.request.close();
      expect(
        await action.copyPendingSignInLink(),
        AuthBrowserCopyResult.notLive,
      );
      expect((await flow).errorCode, 'sync_auth_cancelled');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(harness.writes, isEmpty);
      _expectBrowserUrlPrivate(fixture, fixture.authorizeUri!);
    },
  );

  for (final holdFirstLaunch in [false, true]) {
    test(
      'replacement fences the previous attempt (held launch: $holdFirstLaunch)',
      () async {
        final deadline = ControlledDeadlineClock();
        var now = DateTime.utc(2026);
        final acknowledgement = Completer<bool>();
        final fixture = _SdkFixture()
          ..useLoopback = true
          ..callbackClock = (() => now)
          ..launchTimeout = const Duration(minutes: 10)
          ..launch = (_) =>
              holdFirstLaunch ? acknowledgement.future : Future.value(false);
        await fixture.initialize();
        addTearDown(fixture.close);
        final identities = StreamController<String?>();
        addTearDown(identities.close);
        final leaseReleased = fixture.departures
            .deferDuringAccountReplacement(
              identities.stream,
              currentUserId: () => fixture.partition,
            )
            .first;
        final first = _BrowserFallbackHarness();
        final firstFlow = deadline.run(
          () => first.request.run(fixture.service.signInWithGoogle),
        );
        await fixture.launched.future;
        final original = fixture.authorizeUri!;
        final oldAction = holdFirstLaunch
            ? null
            : await first.action(firstFlow);

        final competing = _BrowserFallbackHarness();
        expect(
          (await competing.request.run(
            fixture.service.signInWithGoogle,
          )).errorCode,
          'sync_auth_in_progress',
        );
        expect(competing.offered.isCompleted, isFalse);
        expect(fixture.departures.isAccountReplacementActive, isTrue);
        expect(fixture.launchCount, 1);

        // Expire through the service while retaining the first request and its
        // native launch, then start the replacement from the lease-release event.
        now = now.add(const Duration(minutes: 5));
        deadline.elapse(const Duration(minutes: 5));
        await leaseReleased;
        fixture.launch = (_) async => false;
        final replacement = _BrowserFallbackHarness();
        final replacementFlow = replacement.request.run(
          fixture.service.signInWithGoogle,
        );
        try {
          await replacement.action(replacementFlow);
          expect(fixture.authorizeUri, isNot(original));
          if (holdFirstLaunch) {
            acknowledgement.complete(false);
            await acknowledgement.future;
            expect(first.offered.isCompleted, isFalse);
          } else {
            expect(
              await oldAction!.copyPendingSignInLink(),
              AuthBrowserCopyResult.notLive,
            );
          }
          expect(first.writes, isEmpty);
          _expectBrowserUrlPrivate(fixture, original);
          expect((await firstFlow).errorCode, 'sync_auth_callback_timed_out');
        } finally {
          if (!acknowledgement.isCompleted) acknowledgement.complete(false);
          replacement.request.close();
          await replacementFlow;
        }
      },
    );
  }

  test('sign-out invalidates a live copy handle', () async {
    final fixture = _SdkFixture()
      ..useLoopback = true
      ..launch = (_) async => false;
    await fixture.initialize();
    addTearDown(fixture.close);
    final harness = _BrowserFallbackHarness();
    final flow = harness.request.run(fixture.service.signInWithGoogle);
    final action = await harness.action(flow);
    await fixture.client.auth.signOut(scope: SignOutScope.local);
    expect(await action.copyPendingSignInLink(), AuthBrowserCopyResult.notLive);
    expect((await flow).errorCode, 'sync_auth_cancelled');
    expect(harness.writes, isEmpty);
    _expectBrowserUrlPrivate(fixture, fixture.authorizeUri!);
  });

  test('retired operation cannot offer fallback after late refusal', () async {
    final acknowledgement = Completer<bool>();
    final fixture = _SdkFixture()
      ..useLoopback = true
      ..launch = (_) => acknowledgement.future;
    await fixture.initialize();
    addTearDown(fixture.close);
    final harness = _BrowserFallbackHarness();
    final flow = harness.request.run(fixture.service.signInWithGoogle);
    await fixture.launched.future;
    await fixture.client.auth.signOut(scope: SignOutScope.local);
    acknowledgement.complete(false);
    expect((await flow).errorCode, 'sync_auth_cancelled');
    expect(harness.offered.isCompleted, isFalse);
    expect(await fixture.storage.readCallbackIntent(), isNull);
  });

  test('a selected callback wins before browser acknowledgement', () async {
    final acknowledgement = Completer<bool>();
    final fixture = _SdkFixture()
      ..useLoopback = true
      ..launch = (_) => acknowledgement.future;
    await fixture.initialize();
    addTearDown(fixture.close);
    final harness = _BrowserFallbackHarness();
    final flow = harness.request.run(fixture.service.signInWithGoogle);
    await fixture.launched.future;
    final redirect = Uri.parse(
      fixture.authorizeUri!.queryParameters['redirect_to']!,
    );
    await _loopbackGet(
      redirect.replace(query: '${redirect.query}&code=fixture-before-ack'),
    );
    expect((await flow).success, isTrue);
    acknowledgement.complete(false);
    expect(harness.offered.isCompleted, isFalse);
    expect(fixture.exchanges, 1);
  });

  test('Linux listener bind failure offers no fallback', () async {
    final logs = captureServiceFailureLogs();
    final fixture = _SdkFixture()..useLoopback = true;
    await fixture.initialize();
    addTearDown(fixture.close);
    final harness = _BrowserFallbackHarness();
    final result = await IOOverrides.runZoned(
      () => harness.request.run(fixture.service.signInWithGoogle),
      serverSocketBind:
          (
            address,
            port, {
            backlog = 0,
            v6Only = false,
            shared = false,
          }) async =>
              throw const SocketException('synthetic listener bind refusal'),
    );
    expect(result.errorCode, 'sync_auth_listener_failed');
    expect(fixture.launchCount, 0);
    expect(harness.offered.isCompleted, isFalse);
    expect(
      logs,
      contains(
        allOf(
          contains('sync.authentication.failed'),
          contains('stage=listener_bind'),
          contains('errorCode=sync_auth_listener_failed'),
        ),
      ),
    );
  });

  test(
    'email sign-in after stalled Google launch survives its late acknowledgement',
    () async {
      final release = Completer<bool>();
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..oauthTimeout = const Duration(seconds: 2)
        ..launchTimeout = const Duration(milliseconds: 20)
        ..launch = (_) => release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final first = await fixture.service.signInWithGoogle();
      expect(first.errorCode, 'sync_auth_launch_timed_out');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        (await fixture.service.signInWithEmail(
          email: 'fixture@fixture.invalid',
          password: 'fixture-password',
        )).success,
        isTrue,
      );
      release.complete(false);
      await _turn();
      expect(fixture.partition, 'candidate');
      expect(fixture.service.currentState, isNot(SyncAuthState.loading));
      expect(fixture.client.auth.currentUser?.id, 'candidate');
    },
  );

  for (final payload in ['code=private-canary', 'error=access_denied']) {
    test(
      'Linux ignores custom-scheme $payload and keeps its flow usable',
      () async {
        final logs = captureServiceFailureLogs();
        final fixture = _SdkFixture()
          ..useLoopback = true
          ..oauthTimeout = const Duration(seconds: 3);
        await fixture.initialize();
        addTearDown(fixture.close);
        final flow = fixture.service.signInWithGoogle();
        await fixture.launched.future;
        expect(
          await fixture.callbacks.observe(
            Uri.parse('unboundchat://auth-callback?$payload'),
          ),
          OwnedAuthCallbackDisposition.ignored,
        );
        expect(fixture.exchanges, 0);
        expect(await fixture.storage.readCallbackIntent(), isNotNull);
        final redirect = Uri.parse(
          fixture.authorizeUri!.queryParameters['redirect_to']!,
        );
        expect(
          (await _loopbackGet(
            redirect.replace(query: '${redirect.query}&code=legitimate'),
          )).statusCode,
          200,
        );
        expect((await flow).success, isTrue);
        expect(fixture.exchanges, 1);
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.authentication.blocked'),
              contains('stage=callback_transport'),
              contains('errorCode='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-canary')));
      },
    );
  }

  test(
    'custom-scheme code and errors require the originating state before selection',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()..oauthTimeout = const Duration(seconds: 3);
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(
        redirect.queryParameters['state'],
        matches(RegExp(r'^[a-f0-9]{64}$')),
      );
      for (final query in [
        'code=private-canary',
        'error=access_denied',
        'state=wrong&code=bogus',
        'state=wrong&error=access_denied',
        'state=${redirect.queryParameters['state']}&state=other&code=bogus',
      ]) {
        expect(
          await fixture.callbacks.observe(
            Uri.parse('unboundchat://auth-callback?$query'),
          ),
          OwnedAuthCallbackDisposition.ignored,
        );
      }
      expect(fixture.exchanges, 0);
      expect(
        (await fixture.callbacks.observe(
          redirect.replace(query: '${redirect.query}&code=legitimate'),
        )),
        OwnedAuthCallbackDisposition.completed,
      );
      expect((await flow).success, isTrue);
      expect(
        logs.where(
          (line) =>
              line.contains('stage=callback_transport') &&
              line.contains('event=sync.authentication.blocked'),
        ),
        hasLength(5),
      );
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'Linux provider cancellation from the bound listener retires only its attempt',
    () async {
      final fixture = _SdkFixture()..useLoopback = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(
        (await _loopbackGet(
          redirect.replace(query: '${redirect.query}&error=access_denied'),
        )).statusCode,
        200,
      );
      expect((await flow).success, isFalse);
      expect(fixture.exchanges, 0);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      await expectLater(
        _loopbackGet(redirect),
        throwsA(isA<http.ClientException>()),
      );
    },
  );

  test(
    'Linux provider error from the bound listener is a rejected callback',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()..useLoopback = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(
        (await _loopbackGet(
          redirect.replace(query: '${redirect.query}&error=server_error'),
        )).statusCode,
        200,
      );
      expect((await flow).errorCode, 'sync_auth_callback_rejected');
      expect(fixture.exchanges, 0);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=callback_dispatch'),
            contains('outcome=refused'),
            contains('errorCode=sync_auth_callback_rejected'),
          ),
        ),
      );
    },
  );

  test(
    'Linux callback that loses its owner on selection stays unavailable',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()..useLoopback = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      // Selection runs after admission and before dispatch, so the dispatch
      // itself finds the callback unowned: an unavailable, not refused, outcome.
      final request = AuthBrowserFallbackRequest(
        onFallback: (_) => fail('The link fallback must not be offered'),
        onBrowserOpened: () {},
        onCallbackSelected: () => fixture.partition = 'fixture-other',
        writeClipboard: (_, _) async => fail('No link was copied'),
      );
      // The opened-browser grace runs on a clock that never advances, so a
      // slow host cannot offer the link before the callback is selected.
      final flow = ControlledDeadlineClock().run(
        () => request.run(fixture.service.signInWithGoogle),
      );
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      expect(
        (await _loopbackGet(
          redirect.replace(query: '${redirect.query}&error=server_error'),
        )).statusCode,
        200,
      );
      expect((await flow).errorCode, 'sync_auth_listener_failed');
      expect(fixture.exchanges, 0);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=callback_dispatch'),
            contains('outcome=unavailable'),
            contains('errorCode=sync_auth_listener_failed'),
          ),
        ),
      );
    },
  );

  for (final entry in {
    'otp_expired': 'link_expired_or_used',
    'flow_state_expired': 'link_expired',
    'flow_state_not_found': 'link_flow_missing_or_used',
    'bad_code_verifier': 'pkce_verifier_mismatch',
  }.entries) {
    test(
      'recovery ${entry.key} is actionable and permits a new email',
      () async {
        final logs = captureServiceFailureLogs();
        final fixture = _SdkFixture()..exchangeRejectionCode = entry.key;
        await fixture.initialize();
        addTearDown(fixture.close);
        final origin = await fixture.storage.accessToken();
        var resumes = 0;
        await fixture.departures.bind(
          owner: Object(),
          prepare: () async {},
          resume: () async {
            resumes++;
          },
        );
        expect(
          await fixture.service.sendPasswordResetEmail('a@fixture.invalid'),
          isTrue,
        );
        final callback = fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-expired',
        );
        expect(
          await fixture.callbacks.observe(callback),
          OwnedAuthCallbackDisposition.refused,
        );
        expect(
          fixture.callbacks.recoveryState,
          OwnedAuthRecoveryState.unavailable,
        );
        expect(resumes, 1);
        expect(fixture.client.auth.currentUser?.id, 'origin');
        expect(await fixture.storage.accessToken(), origin);
        expect(fixture.service.capturePasswordRecoveryAuthority(), isNull);
        expect(await fixture.storage.readCallbackIntent(), isNull);
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.authentication.blocked'),
              contains('stage=code_exchange'),
              contains('reason=${entry.value}'),
              contains('errorCode=sync_auth_callback_rejected'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.authentication.blocked'),
              contains('stage=callback_dispatch'),
              contains('outcome=refused'),
              contains('errorCode=sync_auth_callback_rejected'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-canary')));
        expect(
          await fixture.service.sendPasswordResetEmail('a@fixture.invalid'),
          isTrue,
        );
        expect(fixture.exchanges, 1);
      },
    );
  }

  test('Linux token rejection is logged with code and duration only', () async {
    final logs = captureServiceFailureLogs();
    final fixture = _SdkFixture()
      ..useLoopback = true
      ..rejectExchange = true;
    await fixture.initialize();
    addTearDown(fixture.close);
    final flow = fixture.service.signInWithGoogle();
    await fixture.launched.future;
    final redirect = Uri.parse(
      fixture.authorizeUri!.queryParameters['redirect_to']!,
    );
    await _loopbackGet(
      redirect.replace(
        queryParameters: {
          ...redirect.queryParameters,
          'code': 'fixture-rejected',
        },
      ),
    );
    expect((await flow).success, isFalse);
    expect(
      logs,
      contains(
        allOf(
          contains('event=sync.authentication.failed'),
          contains('stage=code_exchange'),
          contains('errorCode=sync_auth_exchange_failed'),
          contains('errorRuntimeType='),
          contains('elapsedMs='),
        ),
      ),
    );
    expect(logs.join(), isNot(contains('private-canary')));
  });

  test(
    'Linux definite Google rejection retires the claim and permits a retry',
    () async {
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..exchangeRejectionCode = 'flow_state_not_found';
      await fixture.initialize();
      addTearDown(fixture.close);
      Future<void> deliver(String code) async {
        final redirect = Uri.parse(
          fixture.authorizeUri!.queryParameters['redirect_to']!,
        );
        await _loopbackGet(
          redirect.replace(
            queryParameters: {...redirect.queryParameters, 'code': code},
          ),
        );
      }

      final first = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      await deliver('fixture-rejected');
      final rejected = await first;
      expect(rejected.success, isFalse);
      expect(rejected.errorCode, 'sync_auth_callback_rejected');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(fixture.exchanges, 1);

      fixture.exchangeRejectionCode = null;
      var retryEnded = false;
      final retry = fixture.service.signInWithGoogle().whenComplete(
        () => retryEnded = true,
      );
      while (fixture.launchCount < 2 && !retryEnded) {
        await _turn();
      }
      expect(fixture.launchCount, 2);
      await deliver('fixture-retry');
      expect((await retry).success, isTrue);
      expect(fixture.exchanges, 2);
    },
  );

  test(
    'Linux unknown Google exchange outcome keeps the claim and asks for a restart',
    () async {
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..rejectExchange = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final redirect = Uri.parse(
        fixture.authorizeUri!.queryParameters['redirect_to']!,
      );
      await _loopbackGet(
        redirect.replace(
          queryParameters: {
            ...redirect.queryParameters,
            'code': 'fixture-rejected',
          },
        ),
      );
      final result = await flow;
      expect(result.success, isFalse);
      expect(result.errorCode, 'sync_auth_listener_failed');
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
    },
  );

  test(
    'thrown browser launch is classified and logged without provider detail',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()
        ..launch = (_) async => throw StateError('private-canary');
      await fixture.initialize();
      addTearDown(fixture.close);
      expect(
        (await fixture.service.signInWithGoogle()).errorCode,
        'sync_auth_launch_failed',
      );
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=browser_dispatch'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=sync_auth_launch_failed'),
            contains('elapsedMs='),
          ),
        ),
      );
      expect(logs.join(), isNot(contains('private-canary')));
    },
  );

  test(
    'callback expiry joins pending journal retirement before releasing account lock',
    () async {
      final entered = Completer<void>();
      final release = Completer<void>();
      final fixture = _SdkFixture()
        ..useLoopback = true
        ..oauthTimeout = const Duration(milliseconds: 300);
      await fixture.initialize();
      final flow = fixture.service.signInWithGoogle();
      try {
        await fixture.launched.future;
        fixture.secrets.beforeRead = (key) async {
          if (key != SecureAuthCallbackIntentStorage.intentStorageKey) return;
          fixture.secrets.beforeRead = null;
          entered.complete();
          await release.future;
        };
        await entered.future;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        final lease = fixture.departures.tryBeginAccountReplacement();
        lease?.release();
        expect(lease, isNull);
      } finally {
        release.complete();
        expect((await flow).errorCode, 'sync_auth_callback_timed_out');
        expect(await fixture.storage.readCallbackIntent(), isNull);
        await fixture.close();
      }
    },
  );

  for (final stalled in [true, false]) {
    test(
      'desktop ${stalled ? 'stalled' : 'failed'} launch releases ownership',
      () async {
        final logs = captureServiceFailureLogs();
        final release = Completer<bool>();
        final fixture = _SdkFixture()
          ..oauthTimeout = const Duration(seconds: 1)
          ..launchTimeout = const Duration(milliseconds: 20)
          ..launch = (_) => stalled ? release.future : Future.value(false);
        await fixture.initialize();
        final flow = fixture.service.signInWithGoogle();
        try {
          final result = await flow.timeout(const Duration(milliseconds: 500));
          expect(result.success, isFalse);
          expect(
            result.errorCode,
            stalled ? 'sync_auth_launch_timed_out' : 'sync_auth_launch_failed',
          );
          expect(fixture.service.currentState, isNot(SyncAuthState.loading));
          expect(await fixture.storage.readCallbackIntent(), isNull);
          final lease = fixture.departures.tryBeginAccountReplacement();
          expect(lease, isNotNull);
          lease?.release();
          expect(
            logs,
            contains(
              allOf(
                contains(
                  'event=sync.authentication.${stalled ? 'timed_out' : 'failed'}',
                ),
                contains('stage=browser_launch'),
                contains('errorCode='),
                contains('elapsedMs='),
              ),
            ),
          );
          expect(logs.join(), isNot(contains('fixture-anon')));
          expect(logs.join(), isNot(contains('code_challenge')));
        } finally {
          release.complete(true);
          await flow;
          await fixture.close();
        }
      },
    );
  }

  test(
    'desktop double tap has one launch and retry after failure is fresh',
    () async {
      final release = Completer<bool>();
      final fixture = _SdkFixture()..launch = (_) => release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final first = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final rejected = await fixture.service.signInWithGoogle();
      release.complete(false);
      expect(rejected.success, isFalse);
      expect(rejected.errorCode, 'sync_auth_in_progress');
      expect(fixture.launchCount, 1);
      expect((await first).errorCode, 'sync_auth_launch_failed');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      fixture.launch = (_) async => true;
      final retry = fixture.service.signInWithGoogle();
      while (fixture.launchCount < 2) {
        await _turn();
      }
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=fixture-retry'),
        ),
        OwnedAuthCallbackDisposition.completed,
      );
      expect((await retry).success, isTrue);
      expect(fixture.exchanges, 1);
    },
  );

  test(
    'owned desktop rejects foreign implicit duplicate-param links then exchanges actual SDK once',
    () async {
      final fixture = _SdkFixture();
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      for (final link in [
        'https://auth-callback?code=canary',
        'unboundchat://auth-callback?access_token=canary',
        'unboundchat://auth-callback?code=canary&type=recovery',
        'unboundchat://auth-callback?code=a&code=b',
      ]) {
        expect(
          await fixture.callbacks.observe(Uri.parse(link)),
          OwnedAuthCallbackDisposition.ignored,
        );
        expect(fixture.exchanges, 0);
      }
      final first = fixture.callbacks.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=fixture-owned'),
      );
      final duplicate = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-duplicate',
        ),
      );
      expect(duplicate, same(first));
      expect(await first, OwnedAuthCallbackDisposition.completed);
      expect((await flow).success, isTrue);
      expect(fixture.exchanges, 1);
      expect(fixture.partition, 'candidate');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=fixture-owned'),
        ),
        OwnedAuthCallbackDisposition.ignored,
      );
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
      expect(fixture.exchanges, 1);
    },
  );

  test(
    'actual SDK candidate binds before its delayed public signed-in notification',
    () async {
      final eventRelease = Completer<void>();
      final profileRelease = Completer<void>();
      final fixture = _SdkFixture()
        ..replacementEventRelease = eventRelease.future
        ..profileRelease = profileRelease.future;
      await fixture.initialize();
      final flow = fixture.service.signInWithGoogle();
      Future<OwnedAuthCallbackDisposition>? callback;
      try {
        await fixture.launched.future;
        await fixture.replacementOriginDelivered.future;
        callback = fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-delayed-event',
          ),
        );
        await fixture.replacementEventEntered.future;
        await fixture.profileEntered.future;
        expect(fixture.exchanges, 1);
        expect(fixture.client.auth.currentUser?.id, 'candidate');
        expect(fixture.partition, 'origin');
        expect(
          (await fixture.storage.readCallbackIntent())?.phase,
          AuthCallbackPhase.claimed,
        );
        expect(fixture.departures.tryBeginAccountReplacement(), isNull);
        eventRelease.complete();
        // Observe delivery of the real SDK notification while the actual
        // profile effect is still held; its late arrival must remain valid.
        await fixture.replacementEventDelivered.future;
        profileRelease.complete();
        expect(await callback, OwnedAuthCallbackDisposition.completed);
        expect((await flow).success, isTrue);
        expect(fixture.exchanges, 1);
        expect(fixture.partition, 'candidate');
        expect(await fixture.storage.readCallbackIntent(), isNull);
      } finally {
        if (!eventRelease.isCompleted) eventRelease.complete();
        if (!profileRelease.isCompleted) profileRelease.complete();
        await callback;
        await flow;
        // Cancels and joins the actual derived SDK subscription after its
        // held event and physical exchange/profile effects have settled.
        await fixture.close();
      }
    },
  );

  test(
    'owned actual callback is retained before held browser acknowledgement',
    () async {
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.launch = (_) async {
        await release.future;
        return false;
      };
      await fixture.initialize();
      addTearDown(fixture.close);
      var settled = false;
      final flow = fixture.service.signInWithGoogle().then((result) {
        settled = true;
        return result;
      });
      await fixture.launched.future;
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri('unboundchat://auth-callback?code=fixture-early'),
        ),
        OwnedAuthCallbackDisposition.completed,
      );
      await _turn();
      expect(settled, isFalse);
      expect(fixture.departures.tryBeginAccountReplacement(), isNull);
      release.complete();
      expect((await flow).success, isTrue);
      expect(fixture.exchanges, 1);
    },
  );

  test(
    'cancel during actual held token response joins and restores exact prior candidate owner',
    () async {
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.tokenRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=fixture-held'),
      );
      await fixture.tokenEntered.future;
      var disposed = false;
      final disposal = fixture.service.dispose().then((_) => disposed = true);
      await _turn();
      expect(disposed, isFalse);
      expect(fixture.departures.tryBeginAccountReplacement(), isNull);
      release.complete();
      expect(await callback, OwnedAuthCallbackDisposition.cancelled);
      expect((await flow).success, isFalse);
      await disposal;
      expect(fixture.client.auth.currentUser?.id, 'origin');
      expect(fixture.partition, 'origin');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      final retained = await fixture.storage.accessToken();
      expect(jsonDecode(retained!)['user']['id'], 'origin');
    },
  );

  test(
    'malformed profile preserves diagnosis and rolls back without adoption',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()..malformedProfile = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-malformed',
          ),
        ),
        OwnedAuthCallbackDisposition.refused,
      );
      final result = await flow;
      expect(result.errorCode, 'sync_auth_provider_response_invalid');
      expect(fixture.partition, 'origin');
      expect(fixture.client.auth.currentUser?.id, 'origin');
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=profile_verification'),
            contains('errorCode=sync_auth_provider_response_invalid'),
          ),
        ),
      );
    },
  );

  for (final failure in [
    (
      error: const SyncAuthContextChanged(),
      event: 'cancelled',
      code: 'sync_auth_cancelled',
    ),
    (
      error: TimeoutException('private-canary'),
      event: 'timed_out',
      code: 'sync_auth_outcome_unknown',
    ),
    (
      error: const FormatException('private-canary'),
      event: 'failed',
      code: 'sync_auth_provider_response_invalid',
    ),
    (
      error: StateError('private-canary'),
      event: 'failed',
      code: 'sync_auth_state_invalid',
    ),
    (
      error: const PostgrestException(message: 'private-canary', code: '42501'),
      event: 'failed',
      code: 'sync_auth_profile_permission_denied',
    ),
    (
      error: PlatformException(code: 'StorageError', message: 'private-canary'),
      event: 'failed',
      code: 'sync_auth_secure_storage_failed',
    ),
  ]) {
    test(
      'rollback ${failure.code} retains journal and reports exact action',
      () async {
        final logs = captureServiceFailureLogs();
        final fixture = _SdkFixture()..failProfile = true;
        await fixture.initialize();
        addTearDown(fixture.close);
        fixture.activate = (id, isCurrent) async => throw failure.error;
        final flow = fixture.service.signInWithGoogle();
        await fixture.launched.future;
        expect(
          await fixture.callbacks.observe(
            fixture.callbackUri(
              'unboundchat://auth-callback?code=fixture-rollback',
            ),
          ),
          OwnedAuthCallbackDisposition.unavailable,
        );
        expect((await flow).success, isFalse);
        expect(fixture.client.auth.currentUser?.id, 'origin');
        expect(fixture.partition, 'origin');
        expect(
          (await fixture.storage.readCallbackIntent())?.phase,
          AuthCallbackPhase.claimed,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.authentication.${failure.event}'),
              contains('flow=owned_rollback'),
              contains('errorCode=${failure.code}'),
            ),
          ),
        );
        expect(logs.join('\n'), isNot(contains('private-canary')));
        expect(
          logs.join('\n'),
          isNot(contains('sync_auth_unexpected_exception')),
        );
      },
    );
  }

  test(
    'profile refusal preserves prior SDK session and existing app partition',
    () async {
      final fixture = _SdkFixture()..failProfile = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-profile',
          ),
        ),
        OwnedAuthCallbackDisposition.refused,
      );
      final result = await flow;
      expect(result.success, isFalse);
      expect(result.errorCode, 'sync_auth_service_unavailable');
      expect(fixture.service.currentState, SyncAuthState.authenticated);
      expect(fixture.client.auth.currentUser?.id, 'origin');
      expect(fixture.client.auth.currentSession?.accessToken, _originBearer);
      expect(fixture.partition, 'origin');
      // Only the refused candidate's own server session is revoked.
      expect(fixture.logoutBearers, ['Bearer $_candidateBearer']);
      expect(await fixture.storage.readCallbackIntent(), isNull);
    },
  );

  test(
    'planned partition cutover may reconstruct facade while original callback lease completes',
    () async {
      final fixture = _SdkFixture();
      await fixture.initialize();
      addTearDown(fixture.close);
      final original = fixture.service;
      fixture.activate = (id, isCurrent) async {
        fixture.partition = id;
        await original.dispose();
        fixture.service = fixture.buildService();
        return isCurrent();
      };
      final flow = original.signInWithGoogle();
      await fixture.launched.future;
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-cutover',
          ),
        ),
        OwnedAuthCallbackDisposition.completed,
      );
      expect((await flow).success, isTrue);
      expect(fixture.client.auth.currentUser?.id, 'candidate');
      expect(fixture.partition, 'candidate');
      final lease = fixture.departures.tryBeginAccountReplacement();
      expect(lease, isNotNull);
      lease?.release();
    },
  );

  test(
    'reset SDK POST uses approved redirect and early callback waits real lease settlement',
    () async {
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.recoverRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final request = fixture.service.sendPasswordResetEmail(
        'fixture@fixture.invalid',
      );
      await fixture.recoverEntered.future;
      final actualPost = fixture.requests.singleWhere(
        (r) => r.url.path == '/auth/v1/recover',
      );
      expect(
        Uri.parse(
          actualPost.url.queryParameters['redirect_to']!,
        ).resolve('/auth-callback/').toString(),
        'https://unboundchat.net/auth-callback/',
      );
      final body = jsonDecode(actualPost.body) as Map<String, dynamic>;
      expect(body['code_challenge_method'], 's256');
      expect(body['code_challenge'], isA<String>());
      final callback = fixture.callbacks.observe(
        fixture.callbackUri('unboundchat://auth-callback?code=fixture-reset'),
      );
      await _turn();
      expect(fixture.exchanges, 0);
      expect(fixture.departures.tryBeginAccountReplacement(), isNull);
      release.complete();
      expect(await request, isTrue);
      expect(await callback, OwnedAuthCallbackDisposition.recoveryReady);
      expect(fixture.exchanges, 1);
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.ready);
      final authority = fixture.service.capturePasswordRecoveryAuthority();
      expect(authority, isNotNull);
      if (authority == null) fail('Expected exact recovery authority');
      expect(
        (await fixture.service.updatePasswordForRecovery(
          authority: authority,
          password: 'fixture-new-password',
        )).success,
        isTrue,
      );
      expect(fixture.passwordUpdates, 1);
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
      expect(authority.isCurrent, isFalse);
    },
  );

  test(
    'recovery form refresh and A-to-B-to-A cannot dispatch password update',
    () async {
      for (final refresh in [true, false]) {
        final fixture = _SdkFixture();
        await fixture.initialize();
        try {
          expect(
            await fixture.service.sendPasswordResetEmail(
              'fixture@fixture.invalid',
            ),
            isTrue,
          );
          expect(
            await fixture.callbacks.observe(
              fixture.callbackUri(
                'unboundchat://auth-callback?code=fixture-form',
              ),
            ),
            OwnedAuthCallbackDisposition.recoveryReady,
          );
          final authority = fixture.service.capturePasswordRecoveryAuthority();
          if (authority == null) fail('Expected exact recovery authority');
          if (refresh) {
            await fixture.client.auth.refreshSession();
            expect(
              fixture.requests.where(
                (request) =>
                    request.url.path == '/auth/v1/token' &&
                    request.url.queryParameters['grant_type'] ==
                        'refresh_token',
              ),
              hasLength(1),
            );
            expect(
              fixture.client.auth.currentSession?.refreshToken,
              'fixture-refresh-candidate-rotated',
            );
          } else {
            await fixture.client.auth.setInitialSession(
              jsonEncode(_session('foreign')),
            );
            await fixture.client.auth.setInitialSession(
              jsonEncode(_session('candidate')),
            );
          }
          await _turn();
          expect(authority.isCurrent, isFalse);
          expect(
            (await fixture.service.updatePasswordForRecovery(
              authority: authority,
              password: 'fixture-new-password',
            )).success,
            isFalse,
          );
          expect(fixture.passwordUpdates, 0);
          await authority.close();
        } finally {
          await fixture.close();
        }
      }
    },
  );

  test(
    'cancel while OS launch acknowledgement is held releases lease without token dispatch',
    () async {
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.launch = (_) async {
        await release.future;
        return true;
      };
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final logs = captureServiceFailureLogs();
      final disposal = fixture.service.dispose();
      final result = await flow.timeout(const Duration(seconds: 1));
      expect(result.errorCode, 'sync_auth_cancelled');
      await disposal;
      final lease = fixture.departures.tryBeginAccountReplacement();
      expect(lease, isNotNull);
      lease?.release();
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.cancelled'),
            contains('stage=browser_launch'),
            contains('errorCode=sync_auth_cancelled'),
          ),
        ),
      );
      release.complete();
      expect(fixture.exchanges, 0);
      expect(fixture.client.auth.currentUser?.id, 'origin');
      expect(await fixture.storage.readCallbackIntent(), isNull);
    },
  );

  test(
    'owned provider error is visible categorically with zero actual SDK exchange',
    () async {
      for (final error in ['access_denied', 'provider_failed']) {
        final fixture = _SdkFixture();
        await fixture.initialize();
        try {
          final flow = fixture.service.signInWithGoogle();
          await fixture.launched.future;
          expect(
            await fixture.callbacks.observe(
              fixture.callbackUri(
                'unboundchat://auth-callback?error=$error&error_description=canary-description',
              ),
            ),
            error == 'access_denied'
                ? OwnedAuthCallbackDisposition.cancelled
                : OwnedAuthCallbackDisposition.refused,
          );
          final result = await flow;
          expect(result.success, isFalse);
          expect(result.error, isNot(contains('canary')));
          expect(fixture.service.currentState, SyncAuthState.authenticated);
          expect(fixture.exchanges, 0);
          expect(fixture.partition, 'origin');
        } finally {
          await fixture.close();
        }
      }
    },
  );

  test(
    'obsolete bootstrap reports profile cancellation and preserves quarantine',
    () async {
      final logs = captureServiceFailureLogs();
      final release = Completer<void>();
      final fixture = _SdkFixture()..bootstrapRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-bootstrap-held',
        ),
      );
      await fixture.bootstrapEntered.future;
      await fixture.client.auth.setInitialSession(
        jsonEncode(_session('foreign')),
      );
      await fixture.client.auth.setInitialSession(
        jsonEncode(_session('candidate')),
      );
      await _turn();
      release.complete();
      expect(await callback, OwnedAuthCallbackDisposition.unavailable);
      expect((await flow).success, isFalse);
      expect(fixture.partition, 'origin');
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(
        fixture.requests.where(
          (r) => r.url.path == '/rest/v1/user_sync_profiles',
        ),
        isEmpty,
      );
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.cancelled'),
            contains('stage=profile_verification'),
            contains('reason=auth_context_changed'),
            contains('errorCode=sync_auth_cancelled'),
          ),
        ),
      );
      expect(
        logs.join('\n'),
        isNot(contains('sync_auth_unexpected_exception')),
      );
    },
  );

  test(
    'foreign A-to-B-to-A during held profile refuses adoption and never blindly rolls back SDK',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.profileRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-profile-held',
        ),
      );
      await fixture.profileEntered.future;
      final canonicalBeforeProof = await fixture.storage.accessToken();
      expect(jsonDecode(canonicalBeforeProof!)['user']['id'], 'origin');
      await fixture.client.auth.setInitialSession(
        jsonEncode(_session('foreign')),
      );
      await fixture.client.auth.setInitialSession(
        jsonEncode(_session('candidate')),
      );
      await _turn();
      release.complete();
      expect(await callback, OwnedAuthCallbackDisposition.unavailable);
      expect((await flow).success, isFalse);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.cancelled'),
            contains('flow=owned_exchange'),
            contains('reason=auth_context_changed'),
            contains('errorCode=sync_auth_cancelled'),
          ),
        ),
      );
      expect(
        logs.join('\n'),
        isNot(contains('sync_auth_unexpected_exception')),
      );
      expect(fixture.client.auth.currentUser?.id, 'candidate');
      expect(fixture.partition, 'origin');
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(
        jsonDecode((await fixture.storage.accessToken())!)['user']['id'],
        'origin',
      );
    },
  );

  test(
    'cancel during actual held canonical commit joins write and repairs only exact owned candidate',
    () async {
      final fixture = _SdkFixture();
      final entered = Completer<void>();
      final release = Completer<void>();
      await fixture.initialize();
      addTearDown(fixture.close);
      fixture.secrets.beforeWrite = (key, value) async {
        if (key == SecureSupabaseAuthStorage.sessionStorageKey &&
            jsonDecode(value)['user']['id'] == 'candidate' &&
            !entered.isCompleted) {
          entered.complete();
          await release.future;
        }
      };
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-held-commit',
        ),
      );
      await entered.future;
      expect(fixture.partition, 'candidate');
      expect(
        jsonDecode(
          fixture.secrets.values[SecureAuthCallbackIntentStorage
              .intentStorageKey]!,
        )['phase'],
        'claimed',
      );
      var readSettled = false;
      final reading = fixture.storage.readCallbackIntent().whenComplete(
        () => readSettled = true,
      );
      // Attach the expected error before yielding. Cancellation refuses the held
      // canonical commit, so this already queued read observes persistence debt
      // before the later exact owned rollback can settle it.
      final readRefused = expectLater(
        reading,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      var disposed = false;
      final disposal = fixture.service.dispose().then((_) => disposed = true);
      await _turn();
      expect(readSettled, isFalse);
      expect(disposed, isFalse);
      expect(fixture.departures.tryBeginAccountReplacement(), isNull);
      release.complete();
      await readRefused;
      expect(await callback, OwnedAuthCallbackDisposition.cancelled);
      expect((await flow).success, isFalse);
      await disposal;
      expect(fixture.client.auth.currentUser?.id, 'origin');
      expect(fixture.partition, 'origin');
      expect(
        jsonDecode((await fixture.storage.accessToken())!)['user']['id'],
        'origin',
      );
      expect(await fixture.storage.readCallbackIntent(), isNull);
    },
  );

  test(
    'real refresh after binding with unchanged access token cannot promote stale callback session',
    () async {
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.profileRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-refresh-held',
        ),
      );
      await fixture.profileEntered.future;
      final before = fixture.client.auth.currentSession;
      await fixture.client.auth.refreshSession();
      expect(
        fixture.client.auth.currentSession?.accessToken,
        before?.accessToken,
      );
      expect(
        fixture.client.auth.currentSession?.refreshToken,
        isNot(before?.refreshToken),
      );
      release.complete();
      expect(await callback, OwnedAuthCallbackDisposition.unavailable);
      expect((await flow).success, isFalse);
      expect(fixture.partition, 'origin');
      expect(
        jsonDecode((await fixture.storage.accessToken())!)['user']['id'],
        'origin',
      );
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
    },
  );

  for (final (name, server) in [
    (
      'rotated refresh of the candidate is never revoked',
      'fixture-session-candidate',
    ),
    (
      'another session of the candidate user still revokes it',
      'fixture-session-other',
    ),
    ('an unreadable session claim keeps the candidate and is logged', null),
  ]) {
    final sameServerSession = server != 'fixture-session-other';
    test(name, () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()
        ..rotateAccessTokens = true
        ..refreshServerSession = server;
      final release = Completer<void>();
      fixture.profileRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-refresh-rotated',
        ),
      );
      await fixture.profileEntered.future;
      final candidate = fixture.client.auth.currentSession!;
      await fixture.client.auth.refreshSession();
      final held = fixture.client.auth.currentSession!;
      // Supabase rotates the access token on every refresh.
      expect(held.accessToken, isNot(candidate.accessToken));
      expect(held.user.id, candidate.user.id);
      release.complete();
      expect(await callback, OwnedAuthCallbackDisposition.unavailable);
      expect((await flow).success, isFalse);
      expect(fixture.client.auth.currentSession?.accessToken, held.accessToken);
      expect(fixture.partition, 'origin');
      expect(
        fixture.logoutBearers,
        sameServerSession ? isEmpty : ['Bearer ${candidate.accessToken}'],
      );
      final unreadable = logs.where(
        (line) => line.contains('stage=candidate_session_identity'),
      );
      expect(unreadable, hasLength(server == null ? 1 : 0));
      if (server == null) {
        expect(
          unreadable.single,
          allOf(
            contains('event=sync.authentication.degraded'),
            contains('errorType='),
            isNot(contains('fixture-access')),
          ),
        );
      }
    });
  }

  test(
    'refused sign-in whose rollback cutover fails converges on release',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()
        // The adoption proof fails after the sign-in's own cutover.
        ..partitionReady = false
        ..failNextRebuildOf = 'origin';
      await fixture.initialize();
      addTearDown(fixture.close);
      final graph = _RealPartitionGraph(fixture);
      addTearDown(graph.dispose);
      await pumpEventQueue();
      expect(fixture.effects, isEmpty);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      final callback = fixture.callbacks.observe(
        fixture.callbackUri(
          'unboundchat://auth-callback?code=fixture-rollback-blocked',
        ),
      );
      expect(await callback, OwnedAuthCallbackDisposition.unavailable);
      expect((await flow).success, isFalse);
      for (var i = 0; i < 10; i++) {
        await pumpEventQueue();
      }
      expect(fixture.client.auth.currentUser?.id, 'origin');
      expect(fixture.effects.where((effect) => effect.startsWith('rebuild')), [
        'rebuild:candidate',
        'rebuild-failed:origin',
        'rebuild:origin',
      ]);
      expect(graph.state.isReady, isTrue);
      expect(graph.state.activeIdentity.userId, 'origin');
      expect(
        logs,
        contains(
          allOf(
            contains('event=storage.local_data_client.observed'),
            contains('phase=identity_change_reconciled'),
          ),
        ),
      );
    },
  );

  test(
    'foreign session during actual held password PUT remains quarantined and cannot finish recovery',
    () async {
      final fixture = _SdkFixture();
      final release = Completer<void>();
      fixture.updateRelease = release.future;
      await fixture.initialize();
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-update-held',
          ),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      final authority = fixture.service.capturePasswordRecoveryAuthority();
      if (authority == null) fail('Expected exact recovery authority');
      final canonical = await fixture.storage.accessToken();
      final update = fixture.service.updatePasswordForRecovery(
        authority: authority,
        password: 'fixture-new-password',
      );
      await fixture.updateEntered.future;
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      await fixture.client.auth.setInitialSession(
        jsonEncode(_session('foreign')),
      );
      await _turn();
      var disposed = false;
      final disposal = fixture.service.dispose().then((_) => disposed = true);
      await _turn();
      expect(disposed, isFalse);
      expect(fixture.departures.tryBeginAccountReplacement(), isNull);
      release.complete();
      expect((await update).success, isFalse);
      await disposal;
      expect(fixture.passwordUpdates, 1);
      expect(authority.isCurrent, isFalse);
      expect(await fixture.storage.accessToken(), canonical);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(
        fixture.callbacks.recoveryState,
        OwnedAuthRecoveryState.unavailable,
      );
      expect(
        (await fixture.service.updatePasswordForRecovery(
          authority: authority,
          password: 'fixture-repeat',
        )).success,
        isFalse,
      );
      expect(fixture.passwordUpdates, 1);
      await authority.close();
    },
  );

  test(
    'actual same-user refresh fences cold held recovery read before RAM adoption',
    () async {
      final fixture = _SdkFixture();
      await fixture.initialize();
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-cold-ready',
          ),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      await fixture.callbackEvents?.cancel();
      await fixture.callbacks.dispose();
      final cold = OwnedAuthCallbacks(
        storage: fixture.storage,
        currentUserId: () => fixture.partition,
        clock: fixture.storage.authCallbackNow,
        currentSessionDigest: () {
          final session = fixture.client.auth.currentSession;
          return session == null
              ? null
              : sha256
                    .convert(utf8.encode(jsonEncode(session.toJson())))
                    .toString();
        },
        hasRecoveryAdoptionProof: (id) =>
            fixture.partitionReady &&
            fixture.partition == id &&
            fixture.client.auth.currentUser?.id == id,
        coldRecoveryHandler: (intent, code) async =>
            OwnedAuthCallbackDisposition.refused,
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      fixture.secrets.beforeRead = (key) async {
        if (key != SecureAuthCallbackIntentStorage.intentStorageKey) return;
        fixture.secrets.beforeRead = null;
        entered.complete();
        await release.future;
      };
      Future<void>? retirement;
      final events = fixture.client.auth.onAuthStateChange.listen((state) {
        if (state.event == AuthChangeEvent.tokenRefreshed) {
          retirement = cold.invalidateRecoveryAuthority();
        }
      });
      try {
        final recovery = cold.recover();
        await entered.future;
        final before = fixture.client.auth.currentSession;
        await fixture.client.auth.refreshSession();
        await _turn();
        expect(fixture.client.auth.currentUser?.id, 'candidate');
        expect(fixture.partition, 'candidate');
        expect(
          fixture.client.auth.currentSession?.accessToken,
          before?.accessToken,
        );
        expect(
          fixture.client.auth.currentSession?.refreshToken,
          isNot(before?.refreshToken),
        );
        expect(retirement, isNotNull);
        expect(cold.recoveryAuthority, isNull);
        release.complete();
        await recovery;
        await retirement;
        await cold.recover();
        expect(cold.recoveryAuthority, isNull);
        expect(await fixture.storage.readCallbackIntent(), isNull);
        expect(fixture.passwordUpdates, 0);
      } finally {
        if (!release.isCompleted) release.complete();
        await events.cancel();
        await cold.dispose();
      }
    },
  );

  test(
    'actual owned PUT snapshot change adopts matching committed digest before finish',
    () async {
      final fixture = _SdkFixture()..changeUpdatedUserSnapshot = true;
      await fixture.initialize();
      addTearDown(fixture.close);
      expect(
        await fixture.service.sendPasswordResetEmail('fixture@fixture.invalid'),
        isTrue,
      );
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-updated-snapshot',
          ),
        ),
        OwnedAuthCallbackDisposition.recoveryReady,
      );
      final prior = jsonEncode(fixture.client.auth.currentSession!.toJson());
      final authority = fixture.service.capturePasswordRecoveryAuthority();
      if (authority == null) fail('Expected proved form');
      expect(
        (await fixture.service.updatePasswordForRecovery(
          authority: authority,
          password: 'fixture-new-password',
        )).success,
        isTrue,
      );
      final current = jsonEncode(fixture.client.auth.currentSession!.toJson());
      expect(current, isNot(prior));
      expect(await fixture.storage.accessToken(), current);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(fixture.callbacks.recoveryState, OwnedAuthRecoveryState.none);
      expect(fixture.passwordUpdates, 1);
      expect(authority.isCurrent, isFalse);
    },
  );

  for (final busyResponses in [1, 1 << 20]) {
    final freed = busyResponses == 1;
    test(
      'Windows raw signed-in never switches the real partition before profile '
      'proof (${freed ? 'owner busy once' : 'owner always busy'})',
      () async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final logs = captureServiceFailureLogs();
        final held = Completer<void>();
        final fixture = _SdkFixture()
          ..useLoopback = null
          ..freshInstall = true
          ..bootstrapBusyResponses = busyResponses
          ..bootstrapRelease = held.future;
        await fixture.initialize();
        addTearDown(fixture.close);
        addTearDown(() {
          if (!held.isCompleted) held.complete();
        });
        final graph = _RealPartitionGraph(fixture);
        addTearDown(graph.dispose);
        final original = fixture.service;
        final flow = original.signInWithGoogle();
        await fixture.launched.future;
        final redirect = Uri.parse(
          fixture.authorizeUri!.queryParameters['redirect_to']!,
        );
        final callback = _loopbackGet(
          redirect.replace(query: '${redirect.query}&code=fixture-owner-busy'),
        );
        await fixture.bootstrapEntered.future;
        // The SDK already published its unverified candidate to every
        // listener; only the sign-in may cut the partition over, after proof.
        await pumpEventQueue();
        expect(fixture.client.auth.currentUser?.id, 'candidate');
        expect(fixture.effects, isEmpty);
        expect(graph.state.isReady, isTrue);
        expect(graph.state.activeIdentity.isGuest, isTrue);
        held.complete();
        final result = await flow.timeout(const Duration(seconds: 5));
        expect((await callback).statusCode, 200);
        await pumpEventQueue();
        expect(graph.state.isReady, isTrue);
        if (freed) {
          expect(result.success, isTrue);
          // Exactly one cutover, the sign-in's own, after the profile proof.
          expect(fixture.effects.take(3), [
            'bootstrap',
            'bootstrap',
            'profile',
          ]);
          expect(
            fixture.effects.where((effect) => effect.startsWith('rebuild:')),
            ['rebuild:candidate'],
          );
          expect(fixture.effects.last, 'rebuild:candidate');
          expect(graph.state.activeIdentity.userId, 'candidate');
          expect(fixture.logoutBearers, isEmpty);
        } else {
          expect(result.errorCode, 'sync_auth_service_unavailable');
          // The sign-in service was never cancelled by a raw-event rebuild.
          expect(identical(fixture.service, original), isTrue);
          expect(fixture.effects, List.filled(5, 'bootstrap'));
          expect(graph.state.activeIdentity.isGuest, isTrue);
          expect(fixture.client.auth.currentSession, isNull);
          expect(fixture.logoutBearers, ['Bearer $_candidateBearer']);
          expect(
            logs,
            contains(
              allOf(
                contains('event=sync.authentication.degraded'),
                contains('stage=profile_verification'),
                contains('reason=remote_database_busy'),
                contains('errorCode=sync_auth_service_unavailable'),
                contains('providerCode=55_p03'),
              ),
            ),
          );
        }
        expect(
          logs,
          contains(
            allOf(
              contains('event=storage.local_data_client.observed'),
              contains('phase=identity_change_deferred'),
            ),
          ),
        );
      },
    );
  }

  test(
    'busy owner admission retries with bounded jitter and then adopts',
    () async {
      final logs = captureServiceFailureLogs();
      final fixture = _SdkFixture()..bootstrapBusyResponses = 1;
      await fixture.initialize();
      addTearDown(fixture.close);
      final flow = fixture.service.signInWithGoogle();
      await fixture.launched.future;
      expect(
        await fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-busy-once',
          ),
        ),
        OwnedAuthCallbackDisposition.completed,
      );
      expect((await flow).success, isTrue);
      expect(fixture.bootstrapAttempts, 2);
      expect(fixture.ownerAdmissionWaits, hasLength(1));
      expect(
        fixture.ownerAdmissionWaits.single,
        allOf(
          greaterThanOrEqualTo(const Duration(milliseconds: 200)),
          lessThanOrEqualTo(const Duration(milliseconds: 300)),
        ),
      );
      expect(fixture.partition, 'candidate');
      expect(fixture.logoutBearers, isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('event=sync.authentication.degraded'),
            contains('stage=bootstrap_owner_admission'),
            contains('reason=remote_database_busy'),
            contains('providerCode=55_p03'),
            contains('attempt=1'),
          ),
        ),
      );
    },
  );

  for (final freshInstall in [false, true]) {
    final variant = freshInstall ? 'fresh install' : 'prior session';
    test(
      'owner admission that stays busy is retryable and keeps the $variant',
      () async {
        final fixture = _SdkFixture()
          ..freshInstall = freshInstall
          ..bootstrapBusyResponses = 1 << 20;
        await fixture.initialize();
        addTearDown(fixture.close);
        final flow = fixture.service.signInWithGoogle();
        await fixture.launched.future;
        expect(
          await fixture.callbacks.observe(
            fixture.callbackUri(
              'unboundchat://auth-callback?code=fixture-always-busy',
            ),
          ),
          OwnedAuthCallbackDisposition.refused,
        );
        final result = await flow;
        expect(result.success, isFalse);
        expect(result.errorCode, 'sync_auth_service_unavailable');
        expect(fixture.bootstrapAttempts, 5);
        expect(fixture.ownerAdmissionWaits, hasLength(4));
        expect(
          fixture.ownerAdmissionWaits.fold(Duration.zero, (a, b) => a + b),
          lessThan(const Duration(seconds: 5)),
        );
        expect(fixture.partition, freshInstall ? isNull : 'origin');
        expect(
          fixture.client.auth.currentSession?.accessToken,
          freshInstall ? isNull : _originBearer,
        );
        expect(fixture.logoutBearers, ['Bearer $_candidateBearer']);
        expect(await fixture.storage.readCallbackIntent(), isNull);
      },
    );

    test(
      'cancel during held profile revokes only the $variant candidate',
      () async {
        final held = Completer<void>();
        final fixture = _SdkFixture()
          ..freshInstall = freshInstall
          ..profileRelease = held.future;
        await fixture.initialize();
        addTearDown(fixture.close);
        final flow = fixture.service.signInWithGoogle();
        await fixture.launched.future;
        final callback = fixture.callbacks.observe(
          fixture.callbackUri(
            'unboundchat://auth-callback?code=fixture-cancel',
          ),
        );
        await fixture.profileEntered.future;
        final disposal = fixture.service.dispose();
        held.complete();
        expect(await callback, OwnedAuthCallbackDisposition.cancelled);
        expect((await flow).success, isFalse);
        await disposal;
        expect(fixture.partition, freshInstall ? isNull : 'origin');
        expect(
          fixture.client.auth.currentSession?.accessToken,
          freshInstall ? isNull : _originBearer,
        );
        expect(fixture.logoutBearers, ['Bearer $_candidateBearer']);
        expect(await fixture.storage.readCallbackIntent(), isNull);
      },
    );
  }
}

void _expectBrowserUrlPrivate(_SdkFixture fixture, Uri sentinel) {
  expect(fixture.secrets.callbackJournalWrites, isNotEmpty);
  final evidence = [
    fixture.service.currentState.name,
    ...fixture.secrets.callbackJournalWrites,
    ...fixture.secrets.values.values,
  ];
  for (final value in [
    sentinel.toString(),
    sentinel.queryParameters['code_challenge']!,
    sentinel.queryParameters['redirect_to']!,
  ]) {
    expect(evidence.any((entry) => entry.contains(value)), isFalse);
  }
}

typedef _OpenAuthBrowser =
    Future<AuthBrowserOutcome> Function(
      Uri, {
      int? callbackId,
      void Function(LogValue)? onDispatchError,
    });

/// A desktop Google sign-in whose browser acknowledged "opened" at once, with
/// the callback deadlines on a controlled clock.
final class _OpenedLaunch {
  _OpenedLaunch._(this.fixture);

  final _SdkFixture fixture;
  final deadline = ControlledDeadlineClock();
  final harness = _BrowserFallbackHarness();
  late final Future<SyncAuthResult> flow;
  DateTime _now = DateTime.utc(2026);

  static Future<_OpenedLaunch> start({
    bool loopback = true,
    Future<void>? tokenRelease,
  }) async {
    final fixture = _SdkFixture()
      ..useLoopback = loopback
      ..tokenRelease = tokenRelease
      ..launch = (_) async => true;
    final opened = _OpenedLaunch._(fixture);
    fixture.callbackClock = () => opened._now;
    await fixture.initialize();
    addTearDown(fixture.close);
    opened.flow = opened.deadline.run(
      () => opened.harness.request.run(fixture.service.signInWithGoogle),
    );
    await fixture.launched.future;
    if (loopback) {
      await opened.harness.browserOpened.future;
    } else {
      await pumpEventQueue();
    }
    return opened;
  }

  void elapse(Duration duration) {
    _now = _now.add(duration);
    deadline.elapse(duration);
  }

  Future<void> sendCallback() async {
    final redirect = Uri.parse(
      fixture.authorizeUri!.queryParameters['redirect_to']!,
    );
    final response = await _loopbackGet(
      redirect.replace(query: '${redirect.query}&code=fixture-after-opened'),
    );
    expect(response.statusCode, 200);
  }
}

final class _BrowserFallbackHarness {
  final offered = Completer<AuthBrowserFallbackAction>();
  final browserOpened = Completer<void>();
  final writes = <String>[];
  int opened = 0;

  late final request = AuthBrowserFallbackRequest(
    onFallback: offered.complete,
    onBrowserOpened: () {
      opened++;
      if (!browserOpened.isCompleted) browserOpened.complete();
    },
    writeClipboard: (data, _) async {
      writes.add(data.text!);
      return true;
    },
  );

  Future<AuthBrowserFallbackAction> action(Future<SyncAuthResult> flow) =>
      Future.any([
        offered.future,
        flow.then((result) => fail('Sign-in ended early: ${result.errorCode}')),
      ]);
}

final class _IdentityStore implements LocalDataIdentityPersistence {
  LocalDataIdentity value = const LocalDataIdentity.guest();

  @override
  Future<LocalDataIdentity> read() async => value;

  @override
  Future<void> write(LocalDataIdentity identity) async => value = identity;
}

final class _ConfirmationStore implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}

  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;

  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

/// The production graph rebuild disposes and reconstructs the sign-in facade.
final class _RebuildingHooks implements LocalDataPartitionHooks {
  _RebuildingHooks(this.fixture);

  final _SdkFixture fixture;

  @override
  Future<void> cancelChatStreamingIfActive() async {}

  @override
  Future<void> cancelAgentRunsIfActive() async {}

  @override
  Future<void> quiesceBackupsIfActive() async {}

  @override
  Future<void> quiesceSyncIfActive() async {}

  @override
  Future<void> closeDatabaseIfActive() async {}

  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async =>
      throw StateError('Unexpected account erasure');

  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async =>
      throw StateError('Unexpected account erasure');

  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity targetIdentity) async {
    final label = targetIdentity.userId ?? 'guest';
    if (fixture.failNextRebuildOf == label) {
      fixture.failNextRebuildOf = null;
      fixture.effects.add('rebuild-failed:$label');
      throw StateError('fixture rebuild failure');
    }
    fixture.effects.add('rebuild:$label');
    await fixture.service.dispose();
    fixture.service = fixture.buildService();
  }
}

/// The real partition controller, starting at the fixture's partition and
/// following the fixture SDK through startup's own production wiring.
final class _RealPartitionGraph {
  _RealPartitionGraph(this.fixture)
    : container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: RecordingBrowserProfileEngine()),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            _IdentityStore(),
          ),
          localDataSyncConfirmationPersistenceProvider.overrideWithValue(
            _ConfirmationStore(),
          ),
          localDataPartitionHooksProvider.overrideWithValue(
            _RebuildingHooks(fixture),
          ),
        ],
      ) {
    final initial = fixture.partition;
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(
          initial == null
              ? const LocalDataIdentity.guest()
              : LocalDataIdentity.authenticated(initial),
        );
    final controller = container.read(
      localDataPartitionControllerProvider.notifier,
    );
    fixture.departures.followAuthenticatedIdentity(
      controller,
      fixture.client.auth,
    );
    fixture.activate = (id, isCurrent) async {
      final target = id == null
          ? const LocalDataIdentity.guest()
          : LocalDataIdentity.authenticated(id);
      final next = await controller.switchTo(target, isCurrent: isCurrent);
      final ready = next.isReady && next.activeIdentity == target;
      if (ready) fixture.partition = id;
      return ready && isCurrent();
    };
  }

  final _SdkFixture fixture;
  final ProviderContainer container;

  LocalDataPartitionState get state =>
      container.read(localDataPartitionControllerProvider);

  void dispose() => container.dispose();
}

class _LocalHttpOverrides extends HttpOverrides {}

Future<http.Response> _loopbackGet(Uri uri) =>
    HttpOverrides.runWithHttpOverrides(
      () => http.get(uri),
      _LocalHttpOverrides(),
    );
