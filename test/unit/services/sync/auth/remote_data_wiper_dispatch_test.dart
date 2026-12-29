// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/auth/sync_reset_dispatch_journal.dart';
import 'package:unboundchat/services/sync/presigned_s3_blob_store.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import '../../../../helpers/mock_secure_storage_service.dart';

const _owner = 'fixture-owner';
const _bearer = 'e30.e30.fixture';
const _build = '638';
const _generation = 7;
const _generationKey = 'sync_reset_generation';

http.Response _json(Object body, [int status = 200]) => http.Response(
  jsonEncode(body),
  status,
  headers: {'Content-Type': 'application/json'},
);

enum _Refusal {
  updateRequired(426, 'sync_reset_update_required'),
  accountDeleting(423, 'sync_reset_account_deleting');

  const _Refusal(this.status, this.message);
  final int status;
  final String message;

  http.Response response({required bool edge}) => _json(
    edge ? {'error': message} : {'code': 'PT$status', 'message': message},
    status,
  );
}

class _ResetServer {
  int requests = 0;
  int generation = _generation;
  int wipes = 0;
  int pending = 0;
  int retirementPasses = 0;
  bool loseDispatchReply = false;
  bool loseCleanupReply = false;
  bool malformedDispatch = false;
  bool malformedCleanup = false;
  bool cleanupSettles = false;
  _Refusal? dispatchRefusal;
  _Refusal? cleanupRefusal;
  http.Response? rpcFailure;
  http.Response? edgeFailure;
  http.Response Function(http.Request)? retirementContract;

  final dispatches = <({int generation, String capability})>[];
  final legacyWipes = <http.Request>[];
  final actions = <String>[];
  final unexpectedPaths = <String>[];
  final buildHeaders = <String?>[];
  final authorizations = <bool>[];
  String? _admittedCapability;
  void Function()? beforeDispatch;
  Future<void> Function()? beforeAdmission;
  void Function()? beforeCleanup;

  Future<http.Response> handle(http.Request request) async {
    requests++;
    if (!request.url.path.startsWith('/rest/v1/rpc/') &&
        !request.url.path.endsWith('/sync-blob-storage')) {
      unexpectedPaths.add(request.url.path);
      return _json({'error': 'fixture request outside reset'}, 404);
    }
    final build = request.headers['x-unbound-app-build'];
    final buildAllowed =
        build != null &&
        RegExp(r'[0-9]{1,19}').matchAsPrefix(build)?.end == build.length &&
        BigInt.parse(build) >= BigInt.parse(_build);
    buildHeaders.add(build);
    authorizations.add(request.headers['authorization'] == 'Bearer $_bearer');
    if (request.url.path.endsWith('/rpc/wipe_own_sync_data')) {
      legacyWipes.add(request);
      return _Refusal.updateRequired.response(edge: false);
    }
    if (request.url.path.endsWith('/sync-blob-storage') &&
        retirementContract != null) {
      return retirementContract!(request);
    }
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    if (request.url.path.endsWith('/rpc/wipe_own_sync_data_v2')) {
      beforeDispatch?.call();
      final expected = body['p_expected_generation'] as int;
      final capability = body['p_capability'] as String;
      dispatches.add((generation: expected, capability: capability));
      await beforeAdmission?.call();
      if (rpcFailure case final failure?) return failure;
      if (!buildAllowed || dispatchRefusal != null) {
        return (dispatchRefusal ?? _Refusal.updateRequired).response(
          edge: false,
        );
      }
      if (_admittedCapability == null) {
        if (expected != generation) {
          return _json({
            'code': 'P0001',
            'message': 'Stale sync reset generation',
          }, 400);
        }
        _admittedCapability = capability;
        generation++;
        wipes++;
      } else if (_admittedCapability != capability ||
          expected != generation - 1) {
        return _json({
          'code': 'P0001',
          'message': 'Reset capability does not match the pending wipe',
        }, 400);
      }
      if (loseDispatchReply) {
        // A transport error can carry an unsafe detail.
        throw http.ClientException('reply lost: $capability');
      }
      return _json({
        'reset_generation': generation + (malformedDispatch ? 1 : 0),
      });
    }
    final action = body['action'];
    if (action is! String) {
      unexpectedPaths.add(request.url.path);
      return _json({'error': 'fixture request outside reset'}, 404);
    }
    actions.add(action);
    if (!request.url.path.endsWith('/sync-blob-storage') ||
        action != 'retirement-cleanup') {
      return _json({'error': 'sync_delete_denied'}, 403);
    }
    if (!buildAllowed || cleanupRefusal != null) {
      return (cleanupRefusal ?? _Refusal.updateRequired).response(edge: true);
    }
    if (body['resetGeneration'] != '$generation' ||
        body['capability'] != _admittedCapability) {
      return _json({'error': 'sync_delete_denied'}, 403);
    }
    retirementPasses++;
    beforeCleanup?.call();
    if (edgeFailure case final failure?) return failure;
    if (cleanupSettles) pending = 0;
    if (loseCleanupReply) {
      throw http.ClientException('reply lost: ${body['capability']}');
    }
    return _json({'deleted': 0, 'pending': malformedCleanup ? '0' : pending});
  }
}

class _Lane {
  final server = _ResetServer();
  final disk = <String, String>{_generationKey: '$_generation'};
  final logs = <String>[];
  final breadcrumbs = <String>[];

  SupabaseClient? _client;
  SyncAuthService? _service;
  SyncAuthService get service => _service!;
  late SyncResetDispatchJournal journal;
  bool failWrite = false;
  bool failDelete = false;
  Future<void> Function()? afterWrite;
  String build = _build;

  set localGeneration(int generation) => disk[_generationKey] = '$generation';

  Future<void> restart({bool sameLaunch = false}) async {
    await _service?.dispose();
    failWrite = false;
    failDelete = false;
    afterWrite = null;
    final storage = MockSecureStorageService();
    when(
      () => storage.localDataIdentity,
    ).thenReturn(LocalDataIdentity.authenticated(_owner));
    when(() => storage.read(any())).thenAnswer((call) async {
      return disk[call.positionalArguments.single as String];
    });
    when(() => storage.write(any(), any())).thenAnswer((call) async {
      if (failWrite) throw StateError('storage unavailable');
      final [key as String, value as String] = call.positionalArguments;
      disk[key] = value;
      await afterWrite?.call();
    });
    when(() => storage.delete(any())).thenAnswer((call) async {
      if (failDelete) throw StateError('storage unavailable');
      disk.remove(call.positionalArguments.single);
    });
    journal = SyncResetDispatchJournal(storage);

    final client = sameLaunch ? _client! : await _newClient();
    _client = client;
    _service = SyncAuthService(
      supabaseClient: client,
      secureStorage: storage,
      blobStore: PresignedS3BlobStore(supabase: client),
      useLoopbackAuth: false,
    );
    addTearDown(service.dispose);
  }

  Future<SupabaseClient> _newClient() async {
    final client = SupabaseClient(
      'http://127.0.0.1:1',
      'fixture',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      httpClient: MockClient((request) async {
        final response = await server.handle(request);
        return http.Response.bytes(
          response.bodyBytes,
          response.statusCode,
          headers: response.headers,
          request: request,
        );
      }),
    );
    addTearDown(client.dispose);
    await client.auth.recoverSession(
      jsonEncode({
        'access_token': _bearer,
        'token_type': 'bearer',
        'user': {
          'id': _owner,
          'app_metadata': {},
          'user_metadata': {},
          'aud': '',
        },
      }),
    );
    client.headers = {'Authorization': 'Bearer substituted-default'};
    return client;
  }

  void installBuild() {
    PackageInfo.setMockInitialValues(
      appName: '',
      packageName: '',
      version: '',
      buildNumber: build,
      buildSignature: '',
    );
  }

  Future<SyncResetDispatchResult> dispatch() {
    installBuild();
    return service.dispatchFreshReset();
  }

  void expectNoWipeSideEffects(Map<String, String> before) {
    expect(disk, before, reason: 'secure storage contents');
    expect(
      server.requests,
      0,
      reason: 'total server requests across all routes',
    );
  }

  void captureLogs() {
    AppLogger.instance.installSessionSink(logs.add);
    AppLogger.instance.installBreadcrumbSink((event, {category, type, data}) {
      breadcrumbs.add('$event ${jsonEncode(data)}');
    });
  }

  void expectEvent(String event, String reason, {String? code}) {
    final exported = logs.join('\n');
    final breadcrumbText = breadcrumbs.join('\n');
    expect(breadcrumbText, contains('sync.$event'));
    expect(
      logs.any(
        (line) =>
            line.contains('event=sync.$event') &&
            line.contains('reason=$reason') &&
            (code == null || line.contains('errorCode=$code')),
      ),
      isTrue,
      reason: 'sync.$event reason=$reason errorCode=$code',
    );
    for (final entry in server.dispatches) {
      expect(exported.contains(entry.capability), isFalse);
      expect(breadcrumbText.contains(entry.capability), isFalse);
    }
    expect(exported.contains(_bearer), isFalse);
    expect(breadcrumbText.contains(_bearer), isFalse);
  }
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  late _Lane lane;

  setUp(() async {
    lane = _Lane()..captureLogs();
    addTearDown(AppLogger.instance.clearSessionSink);
    addTearDown(AppLogger.instance.clearBreadcrumbSink);
    await lane.restart();
  });

  for (final (label, stalls) in [('throws', false), ('stalls', true)]) {
    late final _Lane buildLane;
    late final Map<String, String> before;
    WipeRemoteResult? result;
    var reads = 0;
    var completedBeforeDeadline = false;

    // PackageInfo has no cache reset. Capture both failed reads before any
    // test seeds the cache, so filtered and shuffled runs use the same setup.
    setUpAll(() async {
      buildLane = _Lane()..captureLogs();
      const channel = MethodChannel('dev.fluttercommunity.plus/package_info');
      final messenger = binding.defaultBinaryMessenger;
      try {
        await buildLane.restart();
        before = Map.of(buildLane.disk);
        fakeAsync((clock) {
          final stalledReply = Completer<Object?>();
          messenger.setMockMethodCallHandler(channel, (call) async {
            reads++;
            if (stalls) return stalledReply.future;
            throw PlatformException(code: 'fixture_read_failed');
          });
          unawaited(
            buildLane.service.wipeAllRemoteData().then((value) {
              result = value;
            }),
          );
          clock.flushMicrotasks();
          completedBeforeDeadline = result != null;
          if (stalls) {
            clock.elapse(InteractionBudgets.storage);
            if (reads > 0) {
              stalledReply.completeError(
                PlatformException(code: 'fixture_late_read_failed'),
              );
              clock.flushMicrotasks();
            }
          }
        });
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        AppLogger.instance.clearSessionSink();
        AppLogger.instance.clearBreadcrumbSink();
      }
    });

    test('legacy wipe fails before dispatch when PackageInfo $label', () {
      buildLane.expectNoWipeSideEffects(before);
      expect(reads, 1);
      expect(result?.success, isFalse);
      if (stalls) {
        expect(completedBeforeDeadline, isFalse);
        // Today a deadline before sending is reported as an unknown outcome;
        // flip this when that classification is fixed.
        expect(result?.outcomeUnknown, isTrue);
        buildLane.expectEvent(
          'remote_wipe.timed_out',
          'deadline_exceeded',
          code: 'sync_auth_outcome_unknown',
        );
      } else {
        expect(result?.outcomeUnknown, isFalse);
        buildLane.expectEvent(
          'remote_wipe.failed',
          'platform_channel_error',
          code: 'sync_auth_unexpected_exception',
        );
      }
    });
  }

  test(
    'legacy wipe and nonce retry send the same installed build as v2',
    () async {
      lane.build = '000638';
      await lane.dispatch();
      final v2Build = lane.server.buildHeaders.first;
      expect(v2Build, '000638');

      final legacy = _Lane();
      await legacy.restart();
      expect((await legacy.service.wipeAllRemoteData()).success, isFalse);
      final nonce = base64Encode(List<int>.filled(32, 7));
      legacy.disk['sync_pending_remote_wipe'] = jsonEncode({
        'generation': _generation + 1,
        'nonce': nonce,
        'blob_cleanup_pending': true,
      });
      expect((await legacy.service.wipeAllRemoteData()).success, isFalse);

      final requests = legacy.server.legacyWipes;
      expect(requests.map((request) => request.method), ['POST', 'POST']);
      expect(jsonDecode(requests.first.body), isNull);
      expect(jsonDecode(requests.last.body), {'p_reset_nonce': nonce});
      expect(requests.map((request) => request.headers['authorization']), [
        'Bearer $_bearer',
        'Bearer $_bearer',
      ]);
      expect(
        requests.map((request) => request.headers['x-unbound-app-build']),
        [v2Build, v2Build],
      );
      lane.expectEvent(
        'remote_wipe.failed',
        'profile_request_rejected',
        code: 'sync_auth_profile_unavailable',
      );
      expect(
        lane.logs.where(
          (line) =>
              line.contains('event=sync.remote_wipe.failed') &&
              line.contains('providerCode=pt426'),
        ),
        hasLength(2),
      );
    },
  );

  for (final (label, build) in [('empty', ''), ('malformed', '638\n')]) {
    test('legacy wipe fails before dispatch when build is $label', () async {
      lane.build = build;
      lane.installBuild();
      final before = Map.of(lane.disk);
      final result = await lane.service.wipeAllRemoteData();
      lane.expectNoWipeSideEffects(before);
      expect(result.success, isFalse);
      expect(result.outcomeUnknown, isFalse);
      lane.expectEvent(
        'remote_wipe.failed',
        'local_state_invalid',
        code: 'sync_auth_state_invalid',
      );
    });
  }

  for (final (wireCode, message, httpStatus, status, event, reason, code) in [
    (
      '55P03',
      'lock not available',
      500,
      'retryLater',
      'remote_wipe.blocked',
      'owner_busy',
      'remote_database_busy',
    ),
    (
      '57014',
      'statement canceled',
      500,
      'retryLater',
      'remote_wipe.timed_out',
      'statement_timeout',
      'operation_timed_out',
    ),
    (
      'P0001',
      'Reset capability does not match the pending wipe',
      400,
      'capabilityMismatch',
      'remote_wipe.blocked',
      'capability_mismatch',
      'remote_database_rejected',
    ),
    (
      'PT401',
      'device_session_revoked',
      401,
      'signInRequired',
      'remote_wipe.blocked',
      'session_revoked',
      'sync_auth_session_rejected',
    ),
  ]) {
    test('RPC $wireCode returns $status with its terminal event', () async {
      lane.server.rpcFailure = _json({
        'code': wireCode,
        'message': message,
      }, httpStatus);
      final result = await lane.dispatch();
      expect(result.status.name, status);
      lane.expectEvent(event, reason, code: code);
      expect(lane.server.dispatches, hasLength(1));
      expect(lane.server.actions, isEmpty);
      final saved = await lane.journal.read();
      if (status == 'capabilityMismatch') {
        expect(saved, isNull);
      } else {
        expect(saved?.phase, SyncResetDispatchPhase.dispatching);
        expect(
          saved?.capability == lane.server.dispatches.single.capability,
          isTrue,
        );
      }
      if (status == 'retryLater') {
        expect(await lane.dispatch(), result);
        await lane.restart(sameLaunch: true);
        expect(await lane.dispatch(), result);
        expect(lane.server.dispatches, hasLength(1));
        await lane.restart();
        lane.server.rpcFailure = null;
        expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
        expect(lane.server.dispatches, hasLength(2));
        expect(
          lane.server.dispatches.last.capability == saved?.capability,
          isTrue,
        );
      }
    });
  }

  for (final (httpStatus, wireError, status, event, code) in [
    (
      403,
      'sync_delete_denied',
      'cleanupDenied',
      'remote_wipe.blocked',
      'sync_cloud_permission_denied',
    ),
    (
      500,
      'blob_operation_failed',
      'cleanupPending',
      'remote_blob_cleanup.degraded',
      'sync_auth_cleanup_pending',
    ),
  ]) {
    test('Edge $httpStatus returns $status with its terminal event', () async {
      lane.server.edgeFailure = _json({'error': wireError}, httpStatus);
      final result = await lane.dispatch();
      expect(result.status.name, status);
      expect(result.resetGeneration, _generation + 1);
      lane.expectEvent(event, wireError, code: code);
      final saved = await lane.journal.read();
      expect(saved?.phase, SyncResetDispatchPhase.cleanupPending);
      expect(
        saved?.capability == lane.server.dispatches.single.capability,
        isTrue,
      );
      expect(lane.server.retirementPasses, 1);
      if (httpStatus == 403) {
        expect(await lane.dispatch(), result);
        await lane.restart(sameLaunch: true);
        expect(await lane.dispatch(), result);
        expect(lane.server.retirementPasses, 1);
      }
      await lane.restart();
      lane.server.edgeFailure = null;
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
      expect(lane.server.retirementPasses, 2);
      expect(lane.server.dispatches, hasLength(1));
    });
  }

  group('Edge response class', () {
    for (final (row, httpStatus, wireError, outcome, reason, code) in [
      (
        'E03',
        401,
        'invalid_token',
        'signInRequired',
        'invalid_token',
        'sync_auth_session_rejected',
      ),
      (
        'E04',
        503,
        'authentication_unavailable',
        'retryLater',
        'authentication_unavailable',
        'sync_auth_service_unavailable',
      ),
      (
        'E06',
        405,
        'method_not_allowed',
        'requestRejected',
        'method_not_allowed',
        'operation_invalid_state',
      ),
      (
        'E08',
        415,
        'invalid_content_type',
        'requestRejected',
        'invalid_content_type',
        'operation_invalid_format',
      ),
      (
        'E09',
        413,
        'request_too_large',
        'requestRejected',
        'request_too_large',
        'operation_invalid_argument',
      ),
      (
        'E10',
        400,
        'invalid_json',
        'requestRejected',
        'invalid_json',
        'operation_invalid_format',
      ),
      (
        'E11',
        400,
        'invalid_reset_capability',
        'requestRejected',
        'invalid_reset_capability',
        'operation_invalid_argument',
      ),
      (
        'E12',
        400,
        'unknown_action',
        'requestRejected',
        'unknown_action',
        'operation_invalid_argument',
      ),
      (
        'E17',
        401,
        null,
        'signInRequired',
        'session_rejected',
        'sync_auth_session_rejected',
      ),
      (
        'E18',
        404,
        null,
        'endpointUnavailable',
        'endpoint_unavailable',
        'remote_schema_unavailable',
      ),
      (
        'E19',
        429,
        null,
        'retryLater',
        'rate_limited',
        'sync_auth_rate_limited',
      ),
    ]) {
      test('$row edge $httpStatus ${wireError ?? reason}', () async {
        lane.server.edgeFailure = _json({'error': ?wireError}, httpStatus);
        final result = await lane.dispatch();
        expect(result.status.name, outcome);
        expect(result.resetGeneration, _generation + 1);
        final saved = await lane.journal.read();
        expect(saved?.phase, SyncResetDispatchPhase.cleanupPending);
        expect(
          saved?.capability == lane.server.dispatches.single.capability,
          isTrue,
        );
        lane.expectEvent('remote_wipe.blocked', reason, code: code);
        if (outcome != 'signInRequired') {
          await lane.restart(sameLaunch: true);
          expect(await lane.dispatch(), result);
          expect(lane.server.retirementPasses, 1);
        }
      });
    }
  });

  group('RPC and PostgREST response class', () {
    for (final (row, httpStatus, sqlCode, message, outcome, reason, code) in [
      (
        'R17',
        500,
        '55000',
        'account_deletion_in_progress',
        'accountDeleting',
        'account_deleting',
        'account_deletion_in_progress',
      ),
      (
        'R18',
        400,
        '22P02',
        'invalid input syntax for type uuid: "invalid"',
        'signInRequired',
        'session_identity_invalid',
        'sync_auth_session_rejected',
      ),
      (
        'R20',
        500,
        '40001',
        'could not serialize access due to concurrent update',
        'retryLater',
        'transaction_conflict',
        'remote_database_busy',
      ),
      (
        'R21',
        500,
        '40P01',
        'deadlock detected',
        'retryLater',
        'transaction_conflict',
        'remote_database_busy',
      ),
      (
        'R44',
        401,
        '42501',
        'permission denied for function wipe_own_sync_data_v2',
        'permissionDenied',
        'rpc_permission_denied',
        'remote_permission_denied',
      ),
      (
        'R45',
        403,
        '42501',
        'permission denied for function wipe_own_sync_data_v2',
        'permissionDenied',
        'rpc_permission_denied',
        'remote_permission_denied',
      ),
      (
        'R46',
        401,
        'PGRST301',
        'JWT verification failed',
        'signInRequired',
        'session_rejected',
        'sync_auth_session_rejected',
      ),
      (
        'R47',
        401,
        'PGRST302',
        'Anonymous access is disabled',
        'signInRequired',
        'session_rejected',
        'sync_auth_session_rejected',
      ),
      (
        'R48',
        401,
        'PGRST303',
        'JWT claims validation failed',
        'signInRequired',
        'session_rejected',
        'sync_auth_session_rejected',
      ),
      (
        'R49',
        500,
        'PGRST300',
        'JWT secret unavailable',
        'serviceMisconfigured',
        'authentication_misconfigured',
        'sync_auth_service_unavailable',
      ),
      (
        'R50',
        404,
        'PGRST202',
        'Could not find the function in the schema cache',
        'endpointUnavailable',
        'endpoint_unavailable',
        'remote_schema_unavailable',
      ),
      (
        'R58',
        503,
        'PGRST000',
        'Database configuration or connection failure',
        'retryLater',
        'database_unavailable',
        'sync_auth_service_unavailable',
      ),
      (
        'R59',
        503,
        'PGRST001',
        'Internal database connection failure',
        'retryLater',
        'database_unavailable',
        'sync_auth_service_unavailable',
      ),
      (
        'R60',
        503,
        'PGRST002',
        'Database unavailable while building schema cache',
        'retryLater',
        'database_unavailable',
        'sync_auth_service_unavailable',
      ),
      (
        'R61',
        504,
        'PGRST003',
        'Connection pool acquisition timeout',
        'retryLater',
        'connection_pool_timeout',
        'operation_timed_out',
      ),
      (
        'R63',
        503,
        '53300',
        'too many connections',
        'retryLater',
        'database_resources_exhausted',
        'sync_auth_service_unavailable',
      ),
      (
        'R64',
        404,
        '42883',
        'function does not exist',
        'endpointUnavailable',
        'endpoint_unavailable',
        'remote_schema_unavailable',
      ),
      (
        'R65',
        404,
        '42P01',
        'relation does not exist',
        'endpointUnavailable',
        'endpoint_unavailable',
        'remote_schema_unavailable',
      ),
      (
        'R66',
        405,
        '25006',
        'cannot execute INSERT in a read-only transaction',
        'serviceMisconfigured',
        'read_only_transaction',
        'remote_database_rejected',
      ),
    ]) {
      test('$row rpc $httpStatus $sqlCode', () async {
        lane.server.rpcFailure = _json({
          'code': sqlCode,
          'message': message,
          'details': null,
          'hint': null,
        }, httpStatus);
        final result = await lane.dispatch();
        expect(result.status.name, outcome);
        expect(result.resetGeneration, isNull);
        final saved = await lane.journal.read();
        expect(saved?.phase, SyncResetDispatchPhase.dispatching);
        expect(
          saved?.capability == lane.server.dispatches.single.capability,
          isTrue,
        );
        lane.expectEvent(
          row == 'R61' ? 'remote_wipe.timed_out' : 'remote_wipe.blocked',
          reason,
          code: code,
        );
        if (outcome != 'signInRequired') {
          await lane.restart(sameLaunch: true);
          expect(await lane.dispatch(), result);
          expect(lane.server.dispatches, hasLength(1));
        }
      });
    }

    for (final (error, outcome, reason, code) in [
      (
        AuthSessionMissingException(),
        'signInRequired',
        'session_rejected',
        'sync_auth_session_rejected',
      ),
      (
        AuthRetryableFetchException(statusCode: '503'),
        'retryLater',
        'authentication_unavailable',
        'sync_auth_service_unavailable',
      ),
    ]) {
      test('R71 SDK refresh $reason', () async {
        lane.server.beforeDispatch = () => throw error;
        final result = await lane.dispatch();
        expect(result.status.name, outcome);
        expect(result.resetGeneration, isNull);
        expect(
          (await lane.journal.read())?.phase,
          SyncResetDispatchPhase.dispatching,
        );
        expect(lane.server.dispatches, isEmpty);
        lane.expectEvent('remote_wipe.blocked', reason, code: code);
      });
    }
  });

  group('RPC refusals that rule out admission', () {
    for (final (row, message, outcome, reason) in [
      (
        'R06 stale session binding',
        'Stale sync reset generation',
        'staleGeneration',
        'stale_generation',
      ),
      (
        'R09 nested decoder failure',
        'Reset capability does not match the pending wipe',
        'capabilityMismatch',
        'capability_mismatch',
      ),
    ]) {
      test(row, () async {
        lane.server.rpcFailure = _json({
          'code': 'P0001',
          'message': message,
        }, 400);
        final result = await lane.dispatch();
        expect(result.status.name, outcome);
        expect(result.resetGeneration, isNull);
        expect(await lane.journal.read(), isNull);
        final refused = lane.server.dispatches.single;
        expect(lane.server.generation, _generation);
        expect(lane.server.wipes, 0);
        lane.expectEvent(
          'remote_wipe.blocked',
          reason,
          code: 'remote_database_rejected',
        );

        await lane.restart(sameLaunch: true);
        lane.server.rpcFailure = null;
        expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
        expect(lane.server.dispatches, hasLength(2));
        expect(
          lane.server.dispatches.last.capability == refused.capability,
          isFalse,
        );
        expect(lane.server.wipes, 1);
      });
    }
  });

  test('retirement cleanup uses the shared wire contract', () async {
    final fixture =
        jsonDecode(
              await File(
                'test/fixtures/sync_reset_retirement_contract.json',
              ).readAsString(),
            )
            as Map<String, dynamic>;
    final request = fixture['request'] as Map<String, dynamic>;
    final headers = (request['headers'] as Map<String, dynamic>)
        .cast<String, String>();
    final body = request['body'] as Map<String, dynamic>;
    final responses = fixture['responses'] as Map<String, dynamic>;

    for (final (wireStatus, outcome) in [
      ('200', 'settled'),
      ('400', 'requestRejected'),
      ('403', 'cleanupDenied'),
      ('423', 'accountDeleting'),
      ('426', 'updateRequired'),
      ('500', 'cleanupPending'),
    ]) {
      await lane.restart();
      // Seed the exact synthetic capability independently of the generator.
      lane.disk[SyncResetDispatchJournal.key] = jsonEncode({
        'expected_generation': int.parse(body['resetGeneration'] as String) - 1,
        'capability': body['capability'],
        'phase': 'cleanupPending',
      });
      final observed = <http.Request>[];
      lane.server.retirementContract = (actual) {
        observed.add(actual);
        return _json(responses[wireStatus]!, int.parse(wireStatus));
      };

      final result = await lane.dispatch();
      final actual = observed.single;
      expect(actual.method, request['method']);
      expect(actual.url.path, request['path']);
      expect(actual.url.hasQuery, isFalse);
      // The SDK adds gateway and client metadata independently of reset.
      expect(
        actual.headers.keys
            .map((key) => key.toLowerCase())
            .where((key) => key != 'apikey' && key != 'x-client-info'),
        unorderedEquals(headers.keys),
      );
      for (final entry in headers.entries) {
        expect(
          actual.headers[entry.key] == entry.value,
          isTrue,
          reason: entry.key,
        );
      }
      final actualBody = jsonDecode(actual.body) as Map<String, dynamic>;
      expect(actualBody.keys, unorderedEquals(body.keys));
      for (final entry in body.entries) {
        expect(actualBody[entry.key] == entry.value, isTrue, reason: entry.key);
      }
      expect(result.status.name, outcome, reason: 'HTTP $wireStatus');
    }
  });

  test(
    'A clearing reply keeps the tuple while an earlier wipe is still live',
    () async {
      final received = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      lane.server.beforeAdmission = () {
        lane.server.beforeAdmission = null;
        received.complete();
        return release.future;
      };
      late void Function() fireDeadline;
      final first = runZoned(
        lane.dispatch,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            if (duration == InteractionBudgets.network) {
              fireDeadline = () {
                expect(timer.isActive, isTrue);
                timer.cancel();
                zone.run(callback);
              };
            }
            return timer;
          },
        ),
      );
      await received.future;
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.failed);
      lane.expectEvent('remote_wipe.blocked', 'dispatch_in_progress');
      fireDeadline();
      expect((await first).status, SyncResetDispatchStatus.dispatchUnknown);
      lane.expectEvent('remote_wipe.timed_out', 'dispatch_unknown');
      final attempt = lane.server.dispatches.single;
      lane.server.rpcFailure = _json({
        'code': 'P0001',
        'message': 'Stale sync reset generation',
      }, 400);
      await lane.restart(sameLaunch: true);
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.staleGeneration,
      );
      lane.expectEvent('remote_wipe.blocked', 'stale_generation');
      expect(lane.server.dispatches, [attempt, attempt]);
      expect(lane.server.wipes, 0);
      final kept = await lane.journal.read();
      expect(kept?.phase, SyncResetDispatchPhase.dispatching);
      expect(kept?.expectedGeneration, attempt.generation);
      expect(kept?.capability == attempt.capability, isTrue);

      lane.server.rpcFailure = null;
      release.complete();
      await Future<void>.delayed(Duration.zero);
      expect(lane.server.wipes, 1);
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.dispatching,
      );
      expect(lane.server.actions, isEmpty);
      final replay = await lane.dispatch();
      expect(replay.status, SyncResetDispatchStatus.settled);
      expect(replay.resetGeneration, _generation + 1);
      expect(lane.server.dispatches, [attempt, attempt, attempt]);
      expect(lane.server.wipes, 1);
    },
  );

  test(
    'A clearing reply keeps an intent loaded without process history',
    () async {
      final seeded = SyncResetDispatchIntent.create(_generation);
      await lane.journal.write(seeded);
      lane.server.rpcFailure = _json({
        'code': 'P0001',
        'message': 'Reset capability does not match the pending wipe',
      }, 400);
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.capabilityMismatch,
      );
      lane.expectEvent('remote_wipe.blocked', 'capability_mismatch');
      final kept = await lane.journal.read();
      expect(kept?.phase, SyncResetDispatchPhase.dispatching);
      expect(kept?.expectedGeneration, seeded.expectedGeneration);
      expect(kept?.capability == seeded.capability, isTrue);
      final attempt = lane.server.dispatches.single;
      expect(attempt.capability == seeded.capability, isTrue);
      expect(attempt.generation, seeded.expectedGeneration);
      lane.server.rpcFailure = null;
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
      expect(lane.server.dispatches, [attempt, attempt]);
      expect(lane.server.wipes, 1);
    },
  );

  test(
    'Edge 426 defers a second explicit cleanup in the same launch',
    () async {
      lane.server.cleanupRefusal = _Refusal.updateRequired;
      final first = await lane.dispatch();
      expect(first.status, SyncResetDispatchStatus.updateRequired);
      expect(first.resetGeneration, _generation + 1);
      lane.expectEvent('remote_wipe.blocked', 'update_required');
      await lane.restart(sameLaunch: true);
      expect(await lane.dispatch(), first);
      expect(lane.server.actions, ['retirement-cleanup']);
      expect(lane.server.dispatches, hasLength(1));
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.cleanupPending,
      );
    },
  );

  test(
    'Edge 401 keeps the tuple and a second explicit call sends again',
    () async {
      final intent = SyncResetDispatchIntent.create(
        _generation,
      ).withPhase(SyncResetDispatchPhase.cleanupPending);
      await lane.journal.write(intent);
      final saved = lane.disk[SyncResetDispatchJournal.key];
      final requests = <http.Request>[];
      lane.server.retirementContract = (request) {
        requests.add(request);
        return _json({'error': 'invalid_token'}, 401);
      };

      final first = await lane.dispatch();
      expect(first.status, SyncResetDispatchStatus.signInRequired);
      expect(first.resetGeneration, intent.resetGeneration);
      lane.expectEvent('remote_wipe.blocked', 'invalid_token');
      expect(requests, hasLength(1));
      expect(lane.disk[SyncResetDispatchJournal.key], saved);

      expect(await lane.dispatch(), first);
      expect(requests, hasLength(2));
      expect(requests.last.body, requests.first.body);
      expect(lane.disk[SyncResetDispatchJournal.key], saved);
    },
  );

  // Local authority can expire before the RPC receives an intent.
  test('a durable pre-send intent admits once after restart', () async {
    lane.afterWrite = lane.service.dispose;
    expect((await lane.dispatch()).status, SyncResetDispatchStatus.failed);
    lane.expectEvent('remote_wipe.failed', 'authority_unavailable');
    final intent = (await lane.journal.read())!;
    expect(intent.phase, SyncResetDispatchPhase.dispatching);
    expect(lane.server.dispatches.length, 0);
    await lane.restart();
    final result = await lane.dispatch();
    expect(result.status, SyncResetDispatchStatus.settled);
    expect(lane.server.wipes, 1);
    expect(
      lane.server.dispatches.single.capability == intent.capability,
      isTrue,
    );
    expect(lane.server.dispatches.single.generation, _generation);
  });

  // Without a durable intent, the caller must stay on the local failure path.
  test(
    'first send waits for durable intent and a failed write sends nothing',
    () async {
      lane.failWrite = true;
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.failed);
      expect(lane.server.dispatches.length, 0);
      lane.expectEvent('remote_wipe.failed', 'intent_write_failed');

      lane.failWrite = false;
      lane.server.beforeDispatch = () =>
          expect(lane.disk.containsKey(SyncResetDispatchJournal.key), isTrue);
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
      expect(base64Decode(lane.server.dispatches.single.capability).length, 32);
      expect(lane.server.authorizations, [true, true]);
    },
  );

  // A lost RPC reply leaves commit unknown.
  test(
    'lost wipe reply replays the same intent and admits only once',
    () async {
      lane.server.loseDispatchReply = true;
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.dispatchUnknown,
      );
      lane.expectEvent('remote_wipe.failed', 'dispatch_unknown');
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.dispatching,
      );
      await lane.restart();
      lane.localGeneration = 99;
      lane.server.loseDispatchReply = false;
      final replay = await lane.dispatch();
      expect(replay.status, SyncResetDispatchStatus.settled);
      expect(replay.resetGeneration, _generation + 1);
      expect(lane.server.wipes, 1);
      expect(lane.server.dispatches.length, 2);
      expect(lane.server.dispatches.toSet().length, 1);
    },
  );

  test(
    'stale generation clears an unadmitted intent with a typed refusal',
    () async {
      lane.server.generation++;
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.staleGeneration,
      );
      expect(await lane.journal.read(), isNull);
      expect(lane.server.wipes, 0);
      expect(lane.server.dispatches.length, 1);
      expect(lane.server.actions, isEmpty);
      lane.expectEvent(
        'remote_wipe.blocked',
        'stale_generation',
        code: 'remote_database_rejected',
      );
    },
  );

  test(
    'retirement alone settles cleanup after restart and retains the receipt',
    () async {
      lane.server.pending = 1;
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.cleanupPending,
      );
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.cleanupPending,
      );
      expect(lane.server.actions, ['retirement-cleanup']);
      lane.expectEvent('remote_blob_cleanup.degraded', 'inventory_pending');
      await lane.restart();
      lane.server.cleanupSettles = true;
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
      expect(lane.server.dispatches.length, 1);
      expect(lane.server.actions, ['retirement-cleanup', 'retirement-cleanup']);
      expect(lane.server.buildHeaders, [_build, _build, _build]);
      expect(lane.server.authorizations, [true, true, true]);
      expect(lane.server.unexpectedPaths, isEmpty);
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.settled,
      );
      await lane.restart();
      expect((await lane.dispatch()).resetGeneration, _generation + 1);
      expect(lane.server.actions, hasLength(2));
    },
  );

  // Cleanup can have completed even if its reply was lost.
  test(
    'lost cleanup reply keeps cleanup pending and resumes without wipe',
    () async {
      lane.server.pending = 1;
      lane.server.cleanupSettles = true;
      lane.server.loseCleanupReply = true;
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.cleanupPending,
      );
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.cleanupPending,
      );
      lane.expectEvent('remote_blob_cleanup.degraded', 'cleanup_unknown');
      await lane.restart();
      lane.server.loseCleanupReply = false;
      expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
      expect(lane.server.retirementPasses, 2);
      expect(lane.server.actions, ['retirement-cleanup', 'retirement-cleanup']);
      expect(lane.server.wipes, 1);
      expect(lane.server.dispatches.length, 1);
      expect(lane.server.unexpectedPaths, isEmpty);
    },
  );

  for (final refusal in _Refusal.values) {
    final typed = switch (refusal) {
      _Refusal.updateRequired => SyncResetDispatchStatus.updateRequired,
      _Refusal.accountDeleting => SyncResetDispatchStatus.accountDeleting,
    };
    final reason = switch (refusal) {
      _Refusal.updateRequired => 'update_required',
      _Refusal.accountDeleting => 'account_deleting',
    };
    final status = refusal.status;
    test('PostgREST $status returns a typed refusal without retry', () async {
      lane.server.dispatchRefusal = refusal;
      expect((await lane.dispatch()).status, typed);
      expect(lane.server.buildHeaders, [_build]);
      expect(lane.server.wipes, 0);
      expect(lane.server.actions, isEmpty);
      lane.expectEvent(
        'remote_wipe.blocked',
        reason,
        code: reason == 'update_required'
            ? 'operation_invalid_state'
            : 'account_deletion_in_progress',
      );
    });
    test('Edge $status returns a typed refusal without retry', () async {
      lane.server.cleanupRefusal = refusal;
      final result = await lane.dispatch();
      expect(result.status, typed);
      expect(result.resetGeneration, _generation + 1);
      expect(lane.server.buildHeaders, [_build, _build]);
      expect(lane.server.actions, ['retirement-cleanup']);
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.cleanupPending,
      );
      lane.expectEvent(
        'remote_wipe.blocked',
        reason,
        code: reason == 'update_required'
            ? 'operation_invalid_state'
            : 'account_deletion_in_progress',
      );
    });
  }

  test(
    'an unreadable or malformed installed build prevents dispatch',
    () async {
      for (final build in ['', '84\n', '١٣', '9' * 20]) {
        lane.build = build;
        expect(
          (await lane.dispatch()).status,
          SyncResetDispatchStatus.buildUnavailable,
        );
      }
      expect(await lane.journal.read(), isNull);
      expect(lane.server.buildHeaders, isEmpty);
      lane.expectEvent('remote_wipe.blocked', 'build_unavailable');
    },
  );

  // A malformed successful reply proves neither admission nor settlement.
  test('malformed success replies never advance the journal', () async {
    lane.server.malformedDispatch = true;
    expect(
      (await lane.dispatch()).status,
      SyncResetDispatchStatus.dispatchUnknown,
    );
    expect(
      (await lane.journal.read())?.phase,
      SyncResetDispatchPhase.dispatching,
    );
    lane.expectEvent('remote_wipe.failed', 'dispatch_unknown');
    lane.server.malformedDispatch = false;
    lane.server.malformedCleanup = true;
    expect(
      (await lane.dispatch()).status,
      SyncResetDispatchStatus.cleanupPending,
    );
    expect(
      (await lane.journal.read())?.phase,
      SyncResetDispatchPhase.cleanupPending,
    );
    lane.expectEvent('remote_blob_cleanup.degraded', 'cleanup_unknown');
  });

  test('reads the installed build number through PackageInfo', () async {
    lane.build = '000638';
    expect((await lane.dispatch()).status, SyncResetDispatchStatus.settled);
    expect(lane.server.buildHeaders, ['000638', '000638']);
  });

  // A caller deadline cannot establish whether the wipe committed.
  test(
    'a dispatch timeout retains its intent and emits the timeout event',
    () async {
      lane.server.beforeDispatch = () => throw TimeoutException('reply lost');
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.dispatchUnknown,
      );
      lane.expectEvent('remote_wipe.timed_out', 'dispatch_unknown');
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.dispatching,
      );
    },
  );

  // A local marker failure cannot safely advance to cleanup.
  test(
    'a failed cleanup marker write prevents the first cleanup call',
    () async {
      lane.server.beforeDispatch = () => lane.failWrite = true;
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.dispatchUnknown,
      );
      lane.expectEvent('remote_wipe.failed', 'cleanup_marker_write_failed');
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.dispatching,
      );
      expect(lane.server.actions, isEmpty);
    },
  );

  // A failed local write leaves the prior phase available for reconciliation.
  test('a failed settled marker write preserves cleanup pending', () async {
    lane.server.beforeCleanup = () => lane.failWrite = true;
    expect(
      (await lane.dispatch()).status,
      SyncResetDispatchStatus.cleanupPending,
    );
    lane.expectEvent(
      'remote_blob_cleanup.degraded',
      'settled_marker_write_failed',
    );
    expect(
      (await lane.journal.read())?.phase,
      SyncResetDispatchPhase.cleanupPending,
    );
  });

  test(
    'a stale refusal with failed deletion reports the storage failure',
    () async {
      lane.server.generation++;
      lane.failDelete = true;
      expect(
        (await lane.dispatch()).status,
        SyncResetDispatchStatus.staleGeneration,
      );
      lane.expectEvent(
        'remote_wipe.failed',
        'stale_intent_clear_failed',
        code: 'sync_auth_secure_storage_failed',
      );
      expect(
        (await lane.journal.read())?.phase,
        SyncResetDispatchPhase.dispatching,
      );
    },
  );

  test(
    'a second caller cannot dispatch while the first owns the journal',
    () async {
      final first = lane.dispatch();
      final second = await lane.dispatch();
      expect(second.status, SyncResetDispatchStatus.failed);
      lane.expectEvent('remote_wipe.blocked', 'dispatch_in_progress');
      expect((await first).status, SyncResetDispatchStatus.settled);
      expect(lane.server.dispatches.length, 1);
    },
  );

  test('an invalid local generation never reaches the server', () async {
    lane.localGeneration = -1;
    expect((await lane.dispatch()).status, SyncResetDispatchStatus.failed);
    lane.expectEvent('remote_wipe.failed', 'generation_read_failed');
    expect(lane.server.dispatches.length, 0);
  });

  test('a corrupt journal fails closed with a content-free event', () async {
    final intent = SyncResetDispatchIntent.create(_generation);
    await lane.journal.write(intent);
    lane.disk.updateAll((_, value) => '$value}');
    expect((await lane.dispatch()).status, SyncResetDispatchStatus.failed);
    expect(lane.server.dispatches.length, 0);
    lane.expectEvent('remote_wipe.failed', 'intent_read_failed');
    expect(lane.logs.join().contains(intent.capability), isFalse);
    expect(lane.breadcrumbs.join().contains(intent.capability), isFalse);
  });

  test('an unknown RPC envelope waits for the next explicit call', () async {
    final timers = <Timer>[];
    addTearDown(() {
      for (final timer in timers) {
        timer.cancel();
      }
    });
    await runZoned(
      () async {
        await lane.restart(sameLaunch: true);
        lane.server.rpcFailure = _json({
          'code': 'P0001',
          'message': 'Unrecognized reset failure',
        }, 400);
        final first = await lane.dispatch();
        expect(
          (await lane.journal.read())?.phase,
          SyncResetDispatchPhase.dispatching,
        );
        expect(first.status, SyncResetDispatchStatus.dispatchUnknown);
        lane.expectEvent(
          'remote_wipe.failed',
          'dispatch_unknown',
          code: 'sync_auth_outcome_unknown',
        );
        final attempt = lane.server.dispatches.single;

        lane.server.rpcFailure = null;
        final auth = lane._client!.auth;
        final authState = lane.service.authStateStream.first;
        await auth.setInitialSession(jsonEncode(auth.currentSession!.toJson()));
        expect(await authState, SyncAuthState.authenticated);
        await Future<void>.delayed(Duration.zero);
        expect(lane.server.dispatches, [attempt]);
        expect(lane.server.actions, isEmpty);
        expect(
          timers.where((timer) => timer.isActive),
          isEmpty,
          reason: 'No timer should still be able to start another attempt.',
        );

        final retry = await lane.dispatch();
        expect(lane.server.dispatches, [attempt, attempt]);
        expect(retry.status, SyncResetDispatchStatus.settled);
        expect(retry.resetGeneration, _generation + 1);
        expect(lane.server.wipes, 1);
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createTimer(zone, duration, callback);
          timers.add(timer);
          return timer;
        },
        createPeriodicTimer: (self, parent, zone, duration, callback) {
          final timer = parent.createPeriodicTimer(zone, duration, callback);
          timers.add(timer);
          return timer;
        },
      ),
    );
  });
}
