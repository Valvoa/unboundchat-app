// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
// ignore: depend_on_referenced_packages
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_scheduler_consent.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:web_socket_channel/adapter_web_socket_channel.dart';
// ignore: depend_on_referenced_packages
import 'package:web_socket/testing.dart' as socket_fixture;
// ignore: depend_on_referenced_packages
import 'package:web_socket/web_socket.dart';

const _wait = Duration(seconds: 8);
const _consent = 'sync_enabled';
const _canary = 'private-canary';
final _writeFailure = StateError('synthetic post-commit write failure');
final _rejectedWrite = _rejectsWrite(_writeFailure);

Matcher _rejectsWrite(StateError cause) => throwsA(
  isA<SecureStorageException>().having(
    (error) => error.cause,
    'cause',
    same(cause),
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  _testResetConsentWriteFaults();

  test('reset restores absent consent when write verification fails', () async {
    final h = await _Harness.start(null);
    h.authStorage.consentReadFaults[2] = StateError(_canary);

    await expectLater(h.settings.completeLocalAccountReset(), _rejectedWrite);

    expect(h.backend.reportedEnableFault, same(_writeFailure));
    expect(h.authStorage.consentReads, 3);
    expect(h.authStorage.consentValues, [null, 'true']);
    expect(h.backend.mutations, ['true', null]);
    expect(h.backend.data.containsKey(h.backend.consentKey), isFalse);
    expect(await h.storage.read(_consent), isNull);
    expect(h.logs.where((line) => line.contains('event=sync.cycle.failed')), [
      allOf(
        contains('trigger=reset_activation_write_check'),
        contains('errorCode=operation_invalid_state'),
      ),
      allOf(
        matches(r'\btrigger=reset_activation\b'),
        contains('errorCode=secure_storage_failure_unclassified'),
      ),
    ]);
    expect(h.failureReadCounts, [
      (preflight: 1, auth: 2),
      (preflight: 1, auth: 2),
    ]);
    expect(h.logs.join(), isNot(contains(_canary)));
    expect(
      h.logs.join(),
      isNot(contains('event=settings.sync_activation_rollback.failed')),
    );
    expect(h.logs.join(), isNot(contains('event=sync.cycle.ok')));
  });

  test('reset restores raw consent when rollback comparison fails', () async {
    const previous = '  legacy: 01\n';
    final h = await _Harness.start(previous);
    h.backend.failEnableWrite = false;
    final activationError = StateError('synthetic readiness failure');
    final comparisonError = SecureStorageException('Synthetic read failure');
    h.auth.beforeMarkReady = () {
      expect(h.backend.data[h.backend.consentKey], 'true');
      expect(h.backend.reportedEnableFault, isNull);
      h.authStorage.consentReadFaults[2] = comparisonError;
      throw activationError;
    };

    await expectLater(
      h.settings.completeLocalAccountReset(),
      throwsA(same(activationError)),
    );

    expect(h.authStorage.consentReads, 2);
    expect(h.authStorage.consentValues, [previous]);
    expect(h.backend.mutations, ['true', previous]);
    expect(h.backend.data[h.backend.consentKey], previous);
    expect(await h.storage.read(_consent), previous);
    expect(
      h.logs.where(
        (line) =>
            line.contains('event=sync.cycle.failed') ||
            line.contains('event=settings.sync_activation_rollback.failed'),
      ),
      [
        allOf(
          contains('event=sync.cycle.failed'),
          contains('trigger=reset_activation'),
          contains('errorCode=operation_invalid_state'),
        ),
        allOf(
          contains('event=settings.sync_activation_rollback.failed'),
          contains('errorCode=secure_storage_failure_unclassified'),
        ),
      ],
    );
    expect(h.logs.join(), isNot(contains('event=sync.cycle.ok')));
  });

  test('reset keeps raw consent when the authoritative read fails', () async {
    for (final previous in ['false', null, 'true', '  legacy: 01\n']) {
      final h = await _Harness.start(previous);
      // A swallowed read failure would otherwise complete activation.
      h.backend.failEnableWrite = false;
      // Auth's first read is enableForResetActivation's snapshot. It runs
      // only after preflight and after channel setup (subscribe() returned
      // true); the SDK join callback may still be pending at that point.
      final fault = h.authStorage.consentReadFaults[1] = SecureStorageException(
        '$_canary read failure',
        cause: StateError(_canary),
      );
      final readyStates = <SyncAuthState>[];
      final readiness = h.auth.authStateStream
          .where((state) => state == SyncAuthState.ready)
          .listen(readyStates.add);
      addTearDown(readiness.cancel);

      final activation = h.settings.completeLocalAccountReset();
      expect(h.sync.isWiping, isTrue);
      await expectLater(activation, throwsA(same(fault)));

      expect(h.preflightStorage.consentReads, 1);
      expect(h.preflightStorage.consentValues, [previous]);
      // Settings calls Auth only after subscribe() returned true, so the
      // consumed fault proves the failing read came after channel setup
      // (subscribe() returned); it does not prove the SDK join completed.
      expect(h.authStorage.consentReadFaults, isEmpty);
      expect(h.authStorage.consentReads, 1);
      expect(h.authStorage.consentValues, isEmpty);
      expect(h.backend.consentMutationAttempts, 0);
      expect(h.backend.mutations, isEmpty);
      expect(h.backend.data[h.backend.consentKey], previous);
      expect(
        h.backend.data.containsKey(h.backend.consentKey),
        previous != null,
      );
      expect(await h.storage.read(_consent), previous);

      expect(readyStates, isEmpty);
      expect(h.auth.currentState, SyncAuthState.authenticated);
      expect(h.sync.isWiping, isFalse);
      expect(h.backend.rollbackSaltDeletes, 1);
      // The realtime channel callback may land after rollback starts, so the
      // ordered witness uses subscribe()'s own authoritative profile line,
      // which is logged before channel setup.
      final activationPath = h.logs.where(
        (line) =>
            line.contains('event=sync.engine_activity.observed') ||
            line.contains('event=sync.realtime_subscribe.trace') ||
            line.contains('event=sync.key_mutation.') ||
            line.contains('event=sync.cycle.') ||
            line.contains('event=settings.sync_activation_rollback.') ||
            line.contains('step=clear_cached') ||
            line.contains('event=sync.realtime_unsubscribe.'),
      );
      expect(activationPath, [
        contains('enabled=true'),
        contains('event=sync.cycle.started'),
        contains('phase=initial_state'),
        allOf(
          contains('event=sync.key_mutation.degraded'),
          contains('name=serialize_key_material_mutation'),
          contains('errorCode=secure_storage_failure_unclassified'),
        ),
        allOf(
          contains('event=sync.cycle.failed'),
          matches(r'\btrigger=reset_activation\b'),
          contains('errorCode=secure_storage_failure_unclassified'),
        ),
        contains('step=clear_cached'),
        contains('event=sync.realtime_unsubscribe.ok'),
        contains('enabled=false'),
      ]);
      expect(h.failureReadCounts, [(preflight: 1, auth: 1)]);
      expect(h.logs.join(), isNot(contains(_canary)));
      await h.close();
    }
  });

  test('R4', () async {
    final h = await _Harness.start('legacy');
    final admission = h.backend.holdRead = _Pause();
    final cleanup = h.backend.holdSaltDelete = _Pause();
    final activation = expectLater(
      h.settings.completeLocalAccountReset(),
      throwsA(isA<SyncOwnershipException>()),
    );
    Future<void>? departure;
    try {
      await Future.any([admission.entered.future, activation]).timeout(_wait);
      expect(admission.entered.isCompleted, isTrue);
      departure = h.auth.signOut();
      await Future.any([cleanup.entered.future, departure]).timeout(_wait);
      expect(cleanup.entered.isCompleted, isTrue);
      expect(h.backend.data[h.backend.consentKey], isNull);
      admission.release();
      await h.activationFailed.future.timeout(_wait);
    } finally {
      admission.release();
      cleanup.release();
      await Future.wait([activation, ?departure]);
    }
    expect(await h.storage.read(_consent), isNull);
    expect(h.backend.mutations, [null]);
  });

  test('R5', () async {
    final h = await _Harness.start('legacy');
    final enable = h.backend.holdEnable = _Pause();
    final activation = expectLater(
      h.settings.completeLocalAccountReset(),
      _rejectedWrite,
    );
    Future<void>? optOut;
    try {
      await Future.any([enable.entered.future, activation]).timeout(_wait);
      expect(enable.entered.isCompleted, isTrue);
      expect(h.backend.data[h.backend.consentKey], 'true');
      optOut = h.settings.setSyncEnabled(false);
      expect(h.backend.mutations, ['true']);
    } finally {
      enable.release();
      await Future.wait([activation, ?optOut]);
    }
    expect(await h.storage.read(_consent), 'false');
    expect(h.backend.mutations, ['true', 'false']);
    expect(h.activationFailed.isCompleted, isTrue);
  });

  test('C', () async {
    for (final previous in [null, '  legacy: 01\n']) {
      final h = await _Harness.start(previous);
      await expectLater(h.settings.completeLocalAccountReset(), _rejectedWrite);
      expect(h.backend.mutations, ['true', previous]);
      expect(await h.storage.read(_consent), previous);
      expect(h.activationFailed.isCompleted, isTrue);
      await h.close();
    }
  });
}

void _testResetConsentWriteFaults() {
  for (final value in <String?>['false', null, 'true']) {
    for (final failedReads in [0, 1]) {
      test(
        'reset preserves consent=$value failedReads=$failedReads failWrite=true',
        () async {
          final h = await _Harness.start(
            value,
            failedPreflightReads: failedReads,
          );
          final writeFault = h.backend.enableWriteFault = StateError(_canary);
          final readyStates = <SyncAuthState>[];
          final readiness = h.auth.authStateStream
              .where((state) => state == SyncAuthState.ready)
              .listen(readyStates.add);
          addTearDown(readiness.cancel);

          final alreadyEnabled = value == 'true';
          // Settings holds the real reset fence, which admits realtime setup
          // before consent is enabled. The SDK uses the in-memory profile and
          // WebSocket peers, including when the existing raw value is false.
          final activation = h.settings.completeLocalAccountReset();
          expect(h.sync.isWiping, isTrue);
          await expectLater(
            activation,
            alreadyEnabled ? completes : _rejectsWrite(writeFault),
          );
          expect(h.preflightStorage.consentReads, failedReads + 1);
          expect(h.preflightStorage.consentValues, [value]);
          // Auth's handle reads the snapshot after subscription, then on a
          // failed write reads back its effect and compares before restoration.
          expect(h.authStorage.consentReads, alreadyEnabled ? 1 : 3);
          expect(h.authStorage.consentValues, [
            value,
            if (!alreadyEnabled) ...['true', 'true'],
          ]);
          expect(
            h.backend.reportedEnableFault,
            alreadyEnabled ? isNull : same(writeFault),
          );
          expect(h.backend.mutations, [
            if (!alreadyEnabled) ...['true', value],
          ]);
          if (alreadyEnabled) expect(h.backend.consentMutationAttempts, 0);
          expect(h.backend.data[h.backend.consentKey], value);
          expect(
            h.backend.data.containsKey(h.backend.consentKey),
            value != null,
          );
          expect(await h.storage.read(_consent), value);

          expect(readyStates, [if (alreadyEnabled) SyncAuthState.ready]);
          expect(
            h.auth.currentState,
            alreadyEnabled ? SyncAuthState.ready : SyncAuthState.authenticated,
          );
          expect(h.sync.isWiping, isFalse);
          expect(h.backend.rollbackSaltDeletes, alreadyEnabled ? 0 : 1);
          final fenceAndRollback = h.logs.where(
            (line) =>
                (line.contains('event=sync.engine_activity.observed') &&
                    line.contains('state=wiping')) ||
                (line.contains('event=sync.encryption_key.started') &&
                    line.contains('step=clear_cached')),
          );
          expect(fenceAndRollback, [
            contains('enabled=true'),
            if (!alreadyEnabled) contains('step=clear_cached'),
            contains('enabled=false'),
          ]);
          final completion = h.logs.where(
            (line) =>
                line.contains('event=sync.cycle.ok') &&
                line.contains('trigger=reset_activation'),
          );
          expect(completion, hasLength(alreadyEnabled ? 1 : 0));

          // The early preflight diagnostic and the terminal write diagnostic
          // share a trigger. Their order and codes identify their producers.
          final failures = h.logs.where(
            (line) => line.contains('event=sync.cycle.failed'),
          );
          expect(failures, [
            if (failedReads == 1)
              allOf(
                contains('trigger=reset_activation'),
                contains('errorCode=operation_invalid_state'),
              ),
            if (!alreadyEnabled)
              allOf(
                contains('trigger=reset_activation'),
                contains('errorCode=secure_storage_failure_unclassified'),
              ),
          ]);
          expect(h.failureReadCounts, [
            if (failedReads == 1) (preflight: 1, auth: 0),
            if (!alreadyEnabled) (preflight: failedReads + 1, auth: 2),
          ]);
          if (value == 'false') {
            expect(
              await isDeviceSyncExplicitlyDisabled(
                () => h.storage.read(_consent),
                'push_only',
                diagnosticScope: h.storage,
              ),
              isTrue,
              reason: 'No upload may pass the shared consent admission check',
            );
          }
          expect(h.logs.join(), isNot(contains(_canary)));
        },
      );
    }
  }
}

final class _Pause {
  final entered = Completer<void>();
  final _released = Completer<void>();

  Future<void> wait() {
    entered.complete();
    return _released.future;
  }

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class _StorageBackend extends TestFlutterSecureStoragePlatform {
  _StorageBackend(SecureStorageService storage)
    : consentKey = storage.physicalKeyForTesting(_consent),
      saltKey = storage.physicalKeyForTesting('sync_encryption_salt'),
      rollbackSaltKey = storage.physicalKeyForTesting('sync_key_salt'),
      super({});

  final String consentKey;
  final String saltKey;
  final String rollbackSaltKey;
  final mutations = <String?>[];
  bool failEnableWrite = true;
  StateError enableWriteFault = _writeFailure;
  StateError? reportedEnableFault;
  int consentMutationAttempts = 0;
  int rollbackSaltDeletes = 0;
  _Pause? holdRead, holdSaltDelete, holdEnable;

  @override
  Future<String?> read({
    required String key,
    required Map<String, String> options,
  }) async {
    final value = await super.read(key: key, options: options);
    if (holdRead case final pause? when key == consentKey) {
      holdRead = null;
      await pause.wait();
    }
    return value;
  }

  @override
  Future<void> write({
    required String key,
    required String value,
    required Map<String, String> options,
  }) async {
    if (key == consentKey) consentMutationAttempts++;
    // A platform retry observes the same failed acknowledgment.
    if (failEnableWrite &&
        key == consentKey &&
        value == 'true' &&
        data[key] == value) {
      throw enableWriteFault;
    }
    await super.write(key: key, value: value, options: options);
    if (key != consentKey) return;
    mutations.add(value);
    if (value == 'true' && failEnableWrite) {
      await holdEnable?.wait();
      reportedEnableFault = enableWriteFault;
      throw enableWriteFault;
    }
  }

  @override
  Future<void> delete({
    required String key,
    required Map<String, String> options,
  }) async {
    if (key == consentKey) consentMutationAttempts++;
    if (holdSaltDelete case final pause? when key == saltKey) {
      await pause.wait();
    }
    await super.delete(key: key, options: options);
    if (key == consentKey) mutations.add(null);
    if (key == rollbackSaltKey) rollbackSaltDeletes++;
  }
}

final class _ConsentReadProbe extends SecureStorageService {
  _ConsentReadProbe({required super.localDataIdentity, this.failedReads = 0});

  final int failedReads;
  int consentReads = 0;
  final consentValues = <String?>[];
  final consentReadFaults = <int, Object>{};

  @override
  Future<String?> read(String key) async {
    if (key != _consent) return super.read(key);
    // Inject at Settings' read boundary to retain its StateError diagnostic.
    if (consentReads++ < failedReads) throw StateError(_canary);
    if (consentReadFaults.remove(consentReads) case final error?) throw error;
    final value = await super.read(key);
    consentValues.add(value);
    return value;
  }
}

final class _ActivationAuth extends SyncAuthService {
  _ActivationAuth({required super.supabaseClient, required super.secureStorage})
    : super(useDesktopGoogleSignIn: true);

  void Function()? beforeMarkReady;

  @override
  void markReady() {
    beforeMarkReady?.call();
    super.markReady();
  }
}

final class _ProfileTransport extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final (body, status) = switch (request.url.path) {
      '/auth/v1/logout' => ('', 204),
      '/rest/v1/rpc/bootstrap_sync_ciphertext_session_v3' => ('true', 200),
      '/rest/v1/user_sync_profiles' => (
        '[{"encryption_salt":"fixture-salt","is_deleted":false,"reset_generation":0,"sync_version":0}]',
        200,
      ),
      final path => throw StateError('Unexpected fixture request: $path'),
    };
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      status,
      headers: {'content-type': 'application/json'},
      request: request,
    );
  }
}

AdapterWebSocketChannel _realtimeTransport(String _, Map<String, String> _) {
  final (client, peer) = socket_fixture.fakes();
  peer.events.listen((event) {
    if (event case TextDataReceived(:final text)) {
      final frame = jsonDecode(text) as List<dynamic>;
      peer.sendText(
        jsonEncode([
          frame[0],
          frame[1],
          frame[2],
          'phx_reply',
          {'status': 'ok', 'response': <String, Object>{}},
        ]),
      );
    }
  });
  return AdapterWebSocketChannel(client);
}

final class _Harness {
  _Harness(
    this.storage,
    this.backend,
    this.preflightStorage,
    this.authStorage,
    this.auth,
    this.sync,
    this.settings,
    this.close,
  );

  final SecureStorageService storage;
  final _StorageBackend backend;
  final _ConsentReadProbe preflightStorage;
  final _ConsentReadProbe authStorage;
  final _ActivationAuth auth;
  final SyncService sync;
  final SettingsSyncController settings;
  final Future<void> Function() close;
  final activationFailed = Completer<void>();
  final logs = <String>[];
  final failureReadCounts = <({int preflight, int auth})>[];

  static Future<_Harness> start(
    String? previous, {
    int failedPreflightReads = 0,
  }) async {
    final identity = LocalDataIdentity.authenticated('consent-owner');
    final storage = SecureStorageService(localDataIdentity: identity);
    final preflightStorage = _ConsentReadProbe(
      localDataIdentity: identity,
      failedReads: failedPreflightReads,
    );
    final authStorage = _ConsentReadProbe(localDataIdentity: identity);
    final backend = _StorageBackend(storage);
    if (previous != null) backend.data[backend.consentKey] = previous;
    final oldBackend = FlutterSecureStoragePlatform.instance;
    FlutterSecureStoragePlatform.instance = backend;
    addTearDown(() => FlutterSecureStoragePlatform.instance = oldBackend);

    final client = SupabaseClient(
      'https://consent.invalid',
      'fixture',
      httpClient: _ProfileTransport(),
      authOptions: const AuthClientOptions(autoRefreshToken: false),
      realtimeClientOptions: const RealtimeClientOptions(
        transport: _realtimeTransport,
      ),
    );
    final payload = base64UrlEncode(
      utf8.encode(jsonEncode({'exp': 4102444800})),
    );
    await client.auth.setInitialSession(
      jsonEncode(
        Session(
          accessToken: 'fixture.$payload.fixture',
          refreshToken: 'fixture-refresh',
          tokenType: 'bearer',
          user: User(
            id: identity.userId!,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: '',
          ),
        ).toJson(),
      ),
    );

    final auth = _ActivationAuth(
      supabaseClient: client,
      secureStorage: authStorage,
    );
    final db = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: identity,
    );
    final encryptionProvider =
        NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
          () => SyncEncryptionService(secureStorage: storage),
        );
    final encryptionContainer = ProviderContainer();
    final analytics = AnalyticsService();
    final sentry = SentryService(analytics: analytics);
    final battery = BatteryService();
    final health = SyncHealthMonitor();
    final sync = SyncService(
      db: db,
      consentStorage: storage,
      encryption: encryptionContainer.read(encryptionProvider.notifier),
      auth: auth,
      queueManager: SyncQueueManager(db),
      batteryService: battery,
      healthMonitor: health,
      sentry: sentry,
      supabase: client,
    );
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(preflightStorage),
        syncAuthProvider.overrideWithValue(auth),
        syncServiceProvider.overrideWithValue(sync),
      ],
    );
    Future<void>? closing;
    final h = _Harness(
      storage,
      backend,
      preflightStorage,
      authStorage,
      auth,
      sync,
      container.read(settingsSyncControllerProvider),
      () => closing ??= () async {
        AppLogger.instance.clearSessionSink();
        await sync.unsubscribeFromRealtime();
        sync.dispose();
        container.dispose();
        encryptionContainer.dispose();
        await auth.dispose();
        await client.dispose();
        await db.close();
        battery.dispose();
        health.dispose();
        sentry.dispose();
        analytics.dispose();
      }(),
    );
    addTearDown(h.close);
    AppLogger.instance.installSessionSink((line) {
      h.logs.add(line);
      if (line.contains('event=sync.cycle.failed')) {
        h.failureReadCounts.add((
          preflight: preflightStorage.consentReads,
          auth: authStorage.consentReads,
        ));
        if (line.contains('trigger=reset_activation') &&
            !h.activationFailed.isCompleted) {
          h.activationFailed.complete();
        }
      }
    });
    return h;
  }
}
