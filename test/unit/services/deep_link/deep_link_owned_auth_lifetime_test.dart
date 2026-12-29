// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:win32/win32.dart'
    show
        APPMODEL_ERROR_NO_PACKAGE,
        ERROR_INSUFFICIENT_BUFFER,
        ERROR_ACCESS_DENIED,
        WindowsException;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/deep_link/deep_link_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/logging/platform_failure_diagnosis.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';

final class _Secrets implements SupabaseAuthSecretStore {
  final values = <String, String>{};
  Future<void> Function(String key)? beforeDelete;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    await beforeDelete?.call(key);
    values.remove(key);
  }
}

final class _Fixture {
  _Fixture() {
    storage = SecureSupabaseAuthStorage(
      legacySessionKey: 'fixture-session',
      secretStore: secrets,
      clock: () => now,
    );
  }
  final secrets = _Secrets();
  final now = DateTime.utc(2026, 10, 2);
  late final SecureSupabaseAuthStorage storage;
  String? user = 'origin';
  String? sdkSession;
  OwnedAuthCallbacks owner(OwnedAuthCallbackHandler handler) =>
      OwnedAuthCallbacks(
        storage: storage,
        currentUserId: () => user,
        clock: () => now,
        currentSessionDigest: () => sdkSession == null
            ? null
            : sha256.convert(utf8.encode(sdkSession!)).toString(),
        hasRecoveryAdoptionProof: (id) => id == user,
        coldRecoveryHandler: handler,
      );
  Future<AuthCallbackIntent> recoveryReady() async {
    final preparing = await storage.prepareCallbackIntent(
      AuthCallbackKind.passwordRecovery,
      expectedUserId: user,
      expiresAt: now.add(const Duration(hours: 1)),
    );
    await storage.setItem(
      key: SecureAuthCallbackIntentStorage.verifierStorageKey,
      value: 'fixture-verifier/passwordRecovery',
    );
    final ready = await storage.armCallbackIntent(preparing);
    final claimed = await storage.claimCallbackIntent(ready);
    sdkSession = 'fixture-proved-session';
    await storage.completeRecoveryIntent(
      claimed,
      userId: user!,
      serializedSession: sdkSession!,
      isCurrent: () => true,
    );
    return (await storage.readCallbackIntent())!;
  }
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);

// Master logged a transient refresh as an error, which every setting keeps.
const _logSettingRows = [
  ('default logs', LogSettings()),
  ('essential logs off', LogSettings(essentialEnabled: false)),
  ('logging off', LogSettings(loggingEnabled: false)),
];

void _useLogSettings(LogSettings settings) {
  final previous = AppLogger.instance.settings;
  AppLogger.instance.updateSettings(settings);
  addTearDown(() => AppLogger.instance.updateSettings(previous));
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
    'Windows identity probe distinguishes package, no package and unknown',
    () {
      for (final packaged in [true, false]) {
        expect(
          DeepLinkService.windowsPackageIdentity(
            query: (length, name) {
              expect(length.value, 0);
              expect(name.address, 0);
              length.value = packaged ? 48 : 0;
              return packaged
                  ? ERROR_INSUFFICIENT_BUFFER
                  : APPMODEL_ERROR_NO_PACKAGE;
            },
          ),
          packaged,
        );
      }
      for (final status in [
        ERROR_ACCESS_DENIED,
        0,
        ERROR_INSUFFICIENT_BUFFER,
      ]) {
        expect(
          () => DeepLinkService.windowsPackageIdentity(query: (_, _) => status),
          throwsA(isA<WindowsException>()),
        );
      }
    },
  );

  for (final packaged in [true, false, null]) {
    test(
      'Windows package identity $packaged fences runtime registration',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var writes = 0;
        var probes = 0;
        final service = DeepLinkService(
          isWindows: true,
          hasWindowsPackageIdentity: () {
            probes++;
            if (packaged == null) throw StateError('PRIVATE_PACKAGE_CANARY');
            return packaged;
          },
          initialLink: () async => null,
          incomingLinks: const Stream<Uri>.empty(),
          registerScheme: () async {
            writes++;
          },
        );
        service.configureAuthCallbacks(
          _Fixture().owner(
            (_, _) async => OwnedAuthCallbackDisposition.completed,
          ),
        );
        await service.initialize();
        addTearDown(service.dispose);
        expect(writes, packaged == false ? 1 : 0);
        expect(probes, 1);
        expect(
          lines,
          contains(
            allOf(
              contains(
                'event=ui.deep_link_scheme_registration.${packaged == null ? 'failed' : 'ok'}',
              ),
              contains(
                'phase=${packaged == null
                    ? 'package_identity'
                    : packaged
                    ? 'manifest_owned'
                    : 'runtime_registration'}',
              ),
            ),
          ),
        );
        if (packaged == null) {
          expect(
            lines,
            contains(
              allOf(
                contains('errorCode=operation_invalid_state'),
                contains('errorRuntimeType=StateError'),
              ),
            ),
          );
        }
        expect(lines.join(), isNot(contains('PRIVATE_PACKAGE_CANARY')));
      },
    );
  }

  const storeCommand =
      r'"C:\Program Files\WindowsApps\Pkg_1.5.200.0_x64__PRIVATE_COMMAND_CANARY\unboundchat.exe" "%1"';
  const outsideCommand =
      r'"C:\Users\PRIVATE_COMMAND_CANARY\AppData\Local\UnboundChat\unboundchat.exe" "%1"';
  for (final (label, command, fileExists, expected) in [
    ('no key', null, false, 'absent'),
    ('missing Store executable', storeCommand, false, 'removed'),
    (
      'missing Store executable in another letter case',
      r'"c:\program files\windowsapps\PRIVATE_COMMAND_CANARY\unboundchat.exe" "%1"',
      false,
      'removed',
    ),
    ('present Store executable', storeCommand, true, 'kept'),
    ('path outside WindowsApps', outsideCommand, false, 'kept'),
    (
      'unquoted command',
      r'C:\Program Files\WindowsApps\PRIVATE_COMMAND_CANARY\unboundchat.exe "%1"',
      false,
      'kept',
    ),
    (
      'unterminated quote',
      r'"C:\Program Files\WindowsApps\PRIVATE_COMMAND_CANARY\unboundchat.exe',
      false,
      'kept',
    ),
    ('empty quoted path', '"" "%1"', false, 'kept'),
    ('empty command', '', false, 'kept'),
  ]) {
    test('packaged Windows start, $label: stale key $expected', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final reads = <String>[];
      final deletes = <String>[];
      final probedFiles = <String>[];
      var writes = 0;
      final service = DeepLinkService(
        isWindows: true,
        hasWindowsPackageIdentity: () => true,
        initialLink: () async => null,
        incomingLinks: const Stream<Uri>.empty(),
        registerScheme: () async {
          writes++;
        },
        readWindowsSchemeCommand: (keyPath) {
          reads.add(keyPath);
          return command;
        },
        deleteWindowsSchemeKey: deletes.add,
        windowsFileExists: (path) {
          probedFiles.add(path);
          return fileExists;
        },
      );
      service.configureAuthCallbacks(
        _Fixture().owner(
          (_, _) async => OwnedAuthCallbackDisposition.completed,
        ),
      );
      await service.initialize();
      addTearDown(service.dispose);
      const keyPath = r'Software\Classes\unboundchat';
      expect(reads, [keyPath]);
      expect(deletes, expected == 'removed' ? [keyPath] : isEmpty);
      if (expected == 'removed') {
        // Only the quoted executable path is probed, never the whole command.
        expect(probedFiles.single, endsWith(r'\unboundchat.exe'));
        expect(probedFiles.single, isNot(contains('"')));
      }
      expect(writes, 0);
      expect(
        lines.singleWhere(
          (line) => line.contains('event=ui.deep_link_scheme_registration.'),
        ),
        allOf(
          contains('event=ui.deep_link_scheme_registration.ok'),
          contains('phase=manifest_owned'),
          contains('packaged=true'),
          contains('runtimeRegistration=false'),
          contains('staleRuntimeKey=$expected'),
        ),
      );
      final log = lines.join();
      expect(log, isNot(contains('PRIVATE_COMMAND_CANARY')));
      expect(log, isNot(contains('WindowsApps')));
      expect(log, isNot(contains('unboundchat.exe')));
    });
  }

  for (final failing in ['read', 'delete']) {
    test('packaged Windows start, stale key $failing failure', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var deletes = 0;
      final service = DeepLinkService(
        isWindows: true,
        hasWindowsPackageIdentity: () => true,
        initialLink: () async => null,
        incomingLinks: const Stream<Uri>.empty(),
        readWindowsSchemeCommand: (_) => failing == 'read'
            ? throw StateError('PRIVATE_COMMAND_CANARY')
            : storeCommand,
        deleteWindowsSchemeKey: (_) {
          deletes++;
          throw StateError('PRIVATE_COMMAND_CANARY');
        },
        windowsFileExists: (_) => false,
      );
      service.configureAuthCallbacks(
        _Fixture().owner(
          (_, _) async => OwnedAuthCallbackDisposition.completed,
        ),
      );
      await service.initialize();
      addTearDown(service.dispose);
      expect(deletes, failing == 'delete' ? 1 : 0);
      expect(
        lines.singleWhere(
          (line) => line.contains('event=ui.deep_link_scheme_registration.'),
        ),
        allOf(
          contains('event=ui.deep_link_scheme_registration.failed'),
          contains('phase=stale_runtime_key'),
          contains('errorCode=operation_invalid_state'),
          contains('errorRuntimeType=StateError'),
        ),
      );
      final log = lines.join();
      expect(log, isNot(contains('PRIVATE_COMMAND_CANARY')));
      expect(log, isNot(contains('WindowsApps')));
    });
  }

  test('unpackaged Windows start never reads or deletes the key', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var staleKeyCalls = 0;
    var writes = 0;
    final service = DeepLinkService(
      isWindows: true,
      hasWindowsPackageIdentity: () => false,
      initialLink: () async => null,
      incomingLinks: const Stream<Uri>.empty(),
      registerScheme: () async {
        writes++;
      },
      readWindowsSchemeCommand: (_) {
        staleKeyCalls++;
        return storeCommand;
      },
      deleteWindowsSchemeKey: (_) => staleKeyCalls++,
      windowsFileExists: (_) {
        staleKeyCalls++;
        return false;
      },
    );
    service.configureAuthCallbacks(
      _Fixture().owner((_, _) async => OwnedAuthCallbackDisposition.completed),
    );
    await service.initialize();
    addTearDown(service.dispose);
    expect(staleKeyCalls, 0);
    expect(writes, 1);
    final line = lines.singleWhere(
      (line) => line.contains('event=ui.deep_link_scheme_registration.'),
    );
    expect(
      line,
      allOf(
        contains('event=ui.deep_link_scheme_registration.ok'),
        contains('phase=runtime_registration'),
        contains('packaged=false'),
        contains('runtimeRegistration=true'),
      ),
    );
    expect(line, isNot(contains('staleRuntimeKey')));
  });

  for (final authStream in [true, false]) {
    test(
      'stream failure identifies ${authStream ? 'auth' : 'native'} source',
      () async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final f = _Fixture();
        final events = StreamController<AuthState>(sync: true);
        final links = StreamController<Uri>(sync: true);
        final service = DeepLinkService(
          initialLink: () async => null,
          incomingLinks: links.stream,
          registerScheme: () async {},
        );
        service.configureAuthCallbacks(
          f.owner((_, _) async => OwnedAuthCallbackDisposition.completed),
          authEvents: events.stream,
        );
        await service.initialize();
        final error = Exception('PRIVATE_CALLBACK_CANARY');
        if (authStream) {
          events.addError(error, StackTrace.current);
        } else {
          links.addError(error, StackTrace.current);
        }
        await _turn();
        final line = lines.singleWhere(
          (line) => line.contains(
            authStream
                ? 'event=sync.auth_session.failed'
                : 'event=ui.deep_link_receive.failed',
          ),
        );
        expect(line, contains('reason=unclassified_exception'));
        expect(
          line,
          contains(
            authStream
                ? 'errorCode=sync_auth_listener_failed'
                : 'errorCode=deep_link_receive_failed',
          ),
        );
        expect(
          line,
          contains('phase=${authStream ? 'auth_stream' : 'native_stream'}'),
        );
        expect(lines.join(), isNot(contains('PRIVATE_CALLBACK_CANARY')));
        await service.dispose();
        await events.close();
        await links.close();
      },
    );
  }

  test('SDK auth failure without a URI is a session failure', () async {
    installPlatformFailureClassifier();
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final events = StreamController<AuthState>(sync: true);
    final links = StreamController<Uri>(sync: true);
    final service = DeepLinkService(
      initialLink: () async => null,
      incomingLinks: links.stream,
      registerScheme: () async {},
    );
    service.configureAuthCallbacks(
      _Fixture().owner((_, _) async => OwnedAuthCallbackDisposition.completed),
      authEvents: events.stream,
    );
    await service.initialize();
    events.addError(const AuthException('PRIVATE_AUTH_CANARY'));
    await _turn();
    expect(
      lines,
      contains(
        allOf(
          contains('event=sync.auth_session.failed'),
          contains('phase=auth_stream'),
          contains('errorCode=auth_failed'),
          contains('errorRuntimeType='),
        ),
      ),
    );
    expect(lines.join(), isNot(contains('event=ui.deep_link_receive.failed')));
    expect(lines.join(), isNot(contains('event=ui.deep_link.observed')));
    expect(lines.join(), isNot(contains('PRIVATE_AUTH_CANARY')));
    await service.dispose();
    await events.close();
    await links.close();
  });

  Future<void> transientRefreshCase(LogSettings settings) async {
    installPlatformFailureClassifier();
    _useLogSettings(settings);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final events = StreamController<AuthState>(sync: true);
    final links = StreamController<Uri>(sync: true);
    final service = DeepLinkService(
      initialLink: () async => null,
      incomingLinks: links.stream,
      registerScheme: () async {},
    );
    service.configureAuthCallbacks(
      _Fixture().owner((_, _) async => OwnedAuthCallbackDisposition.completed),
      authEvents: events.stream,
    );
    await service.initialize();
    Iterable<String> failed() =>
        lines.where((line) => line.contains('event=sync.auth_session.failed'));
    // GoTrue keeps the session and retries: network/5xx, then a deadline.
    events.addError(
      AuthRetryableFetchException(
        message: 'PRIVATE_REFRESH_CANARY',
        statusCode: '503',
      ),
    );
    events.addError(
      AuthRetryableFetchException(message: 'PRIVATE_REFRESH_CANARY'),
    );
    events.addError(TimeoutException('PRIVATE_REFRESH_CANARY'));
    await _turn();
    expect(failed(), isEmpty);
    Iterable<String> transient(String outcome) => lines.where(
      (line) => line.contains('event=sync.authentication.$outcome'),
    );
    expect(transient('degraded'), hasLength(2));
    expect(
      transient('degraded'),
      everyElement(
        allOf(
          contains('phase=auth_stream'),
          contains('reason=auth_service_unavailable'),
          contains('errorCode=sync_auth_service_unavailable'),
        ),
      ),
    );
    expect(
      transient('timed_out').single,
      allOf(
        contains('phase=auth_stream'),
        contains('reason=deadline_exceeded'),
        contains('errorCode=sync_auth_outcome_unknown'),
      ),
    );
    // A rejected stored session is still a failure on the same listener.
    events.addError(
      const AuthException('PRIVATE_SESSION_CANARY', code: 'session_missing'),
    );
    await _turn();
    expect(failed(), hasLength(1));
    expect(
      failed().single,
      allOf(
        contains('phase=auth_stream'),
        contains('reason=auth_rejected'),
        contains('errorCode=auth_failed'),
      ),
    );
    expect(lines.join(), isNot(contains('PRIVATE_REFRESH_CANARY')));
    expect(lines.join(), isNot(contains('PRIVATE_SESSION_CANARY')));
    await service.dispose();
    await events.close();
    await links.close();
  }

  for (final (label, settings) in _logSettingRows) {
    test(
      'transient token refresh failure is not a session failure, $label',
      () => transientRefreshCase(settings),
    );
  }

  Future<void> lateOwnerCase(WidgetTester tester, LogSettings settings) async {
    installPlatformFailureClassifier();
    _useLogSettings(settings);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var serviceAvailable = false;
    final paths = <String>{};
    final auth = GoTrueClient(
      url: 'https://fixture.invalid/auth/v1',
      autoRefreshToken: false,
      httpClient: MockClient((request) async {
        // Runs inside tester.pump, where a guarded expect cannot run.
        paths.add(request.url.path);
        if (!serviceAvailable) {
          return http.Response('PRIVATE_REFRESH_CANARY', 503);
        }
        final session = Session(
          accessToken: 'synthetic-access',
          refreshToken: 'synthetic-refresh-next',
          tokenType: 'bearer',
          expiresIn: 3600,
          user: const User(
            id: 'origin',
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '',
          ),
        );
        return http.Response(jsonEncode(session.toJson()), 200);
      }),
    );
    final service = DeepLinkService(
      initialLink: () async => null,
      incomingLinks: const Stream<Uri>.empty(),
      registerScheme: () async {},
    );
    // Startup installs this listener before SyncAuthService subscribes.
    service.configureAuthCallbacks(
      _Fixture().owner((_, _) async => OwnedAuthCallbackDisposition.completed),
      authEvents: auth.onAuthStateChange,
    );
    Object? refreshFailure;
    unawaited(
      auth
          .refreshSession('synthetic-refresh')
          .then<void>(
            (_) {},
            onError: (Object error) => refreshFailure = error,
          ),
    );
    // GoTrue retries inside its tick, then reports the failure once.
    await tester.pump(const Duration(minutes: 1));
    expect(refreshFailure, isA<AuthRetryableFetchException>());
    serviceAvailable = true;
    Session? refreshed;
    unawaited(
      auth
          .refreshSession('synthetic-refresh')
          .then<void>((response) => refreshed = response.session),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(refreshed?.refreshToken, 'synthetic-refresh-next');
    expect(paths, {'/auth/v1/token'});
    // The SDK stream replays only its newest item to a late subscriber.
    final lateEvents = <AuthChangeEvent>[];
    final lateErrors = <Object>[];
    final late = auth.onAuthStateChange.listen(
      (state) => lateEvents.add(state.event),
      onError: (Object error) => lateErrors.add(error),
    );
    await tester.pump();
    expect(lateEvents, [AuthChangeEvent.tokenRefreshed]);
    expect(lateErrors, isEmpty);
    // The early listener's row is the only trace of that failure.
    final auths = lines.where(
      (line) =>
          line.contains('event=sync.auth_session.') ||
          line.contains('event=sync.authentication.'),
    );
    expect(auths, hasLength(1));
    expect(
      auths.single,
      allOf(
        contains('event=sync.authentication.degraded'),
        contains('phase=auth_stream'),
        contains('reason=auth_service_unavailable'),
        contains('errorCode=sync_auth_service_unavailable'),
      ),
    );
    expect(lines.join(), isNot(contains('PRIVATE_REFRESH_CANARY')));
    var released = false;
    unawaited(
      Future.wait<void>([
        late.cancel(),
        service.dispose(),
      ]).then((_) => released = true),
    );
    // A cancelled subscription completes through the root zone, outside the
    // fake clock: yield real turns until both owners have released.
    for (var turn = 0; turn < 8 && !released; turn++) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    expect(released, isTrue);
    auth.dispose();
  }

  for (final (label, settings) in _logSettingRows) {
    testWidgets(
      'refresh failure replaced before a late owner keeps one row, $label',
      (tester) => lateOwnerCase(tester, settings),
    );
  }

  for (final cold in [true, false]) {
    for (final kind in AuthCallbackKind.values) {
      test('${cold ? 'cold' : 'warm'} callback routes ${kind.name}', () async {
        final f = _Fixture();
        final owner = f.owner((intent, code) async {
          expect(intent.kind, kind);
          expect(code, 'fixture-code');
          return OwnedAuthCallbackDisposition.completed;
        });
        final links = StreamController<Uri>(sync: true);
        final initial = Completer<Uri?>();
        final registered = Completer<void>();
        final service = DeepLinkService(
          initialLink: () => initial.future,
          incomingLinks: links.stream,
          registerScheme: () async => registered.complete(),
        );
        service.configureAuthCallbacks(owner);
        // Hold the initial read while sign-in prepares its request owner.
        final initializing = service.initialize();
        await registered.future;
        final received = Completer<void>();
        final intent = await owner.prepare(
          kind,
          expectedUserId: f.user,
          expiresAt: f.now.add(const Duration(hours: 1)),
          warmHandler: (intent, code) async {
            expect(intent.kind, kind);
            expect(code, 'fixture-code');
            await owner.claimOwned(intent);
            received.complete();
            return OwnedAuthCallbackDisposition.completed;
          },
        );
        await f.storage.setItem(
          key: SecureAuthCallbackIntentStorage.verifierStorageKey,
          value: kind == AuthCallbackKind.passwordRecovery
              ? 'fixture-verifier/passwordRecovery'
              : 'fixture-verifier',
        );
        await owner.arm(intent);
        owner.markPreparationSettled(intent);
        final callback = intent.customSchemeRedirect(
          '${DeepLinkService.deepLinkUrl}?code=fixture-code',
        );
        if (cold) {
          initial.complete(callback);
        } else {
          initial.complete(null);
          await initializing;
          links.add(callback);
        }
        await received.future;
        await initializing;
        expect(
          await owner.outcome(intent),
          OwnedAuthCallbackDisposition.completed,
        );
        await service.dispose();
        await links.close();
      });
    }
  }

  test('cold password handoff recovers its persisted request owner', () async {
    final f = _Fixture();
    final original = f.owner(
      (_, _) async => throw StateError('unexpected exchange'),
    );
    final intent = await original.prepare(
      AuthCallbackKind.passwordRecovery,
      expectedUserId: f.user,
      expiresAt: f.now.add(const Duration(hours: 1)),
    );
    await f.storage.setItem(
      key: SecureAuthCallbackIntentStorage.verifierStorageKey,
      value: 'fixture-verifier/passwordRecovery',
    );
    await original.arm(intent);
    original.markPreparationSettled(intent);
    final callback = intent.customSchemeRedirect(
      '${DeepLinkService.deepLinkUrl}?code=fixture-cold-code',
    );
    await original.dispose();

    var exchanges = 0;
    late OwnedAuthCallbacks recovered;
    recovered = f.owner((intent, code) async {
      expect(intent.kind, AuthCallbackKind.passwordRecovery);
      expect(code, 'fixture-cold-code');
      await recovered.claimOwned(intent);
      exchanges++;
      return OwnedAuthCallbackDisposition.completed;
    });
    final links = StreamController<Uri>(sync: true);
    final service = DeepLinkService(
      initialLink: () async => callback,
      incomingLinks: links.stream,
      registerScheme: () async {},
    );
    service.configureAuthCallbacks(recovered);
    await service.initialize();
    expect(exchanges, 1);
    // app_links may replay the initial intent through its stream too.
    links.add(callback);
    await _turn();
    expect(exchanges, 1);
    await service.dispose();
    await links.close();
  });

  test(
    'cold and warm delivery share the one actual held token exchange',
    () async {
      final f = _Fixture();
      final entered = Completer<void>();
      final release = Completer<void>();
      var exchanges = 0;
      late OwnedAuthCallbacks owner;
      Future<OwnedAuthCallbackDisposition> exchange(
        OwnedAuthIntent intent,
        String code,
      ) async {
        await owner.claimOwned(intent);
        exchanges++;
        entered.complete();
        await release.future;
        return OwnedAuthCallbackDisposition.completed;
      }

      owner = f.owner(exchange);
      final intent = await owner.prepare(
        AuthCallbackKind.google,
        expectedUserId: f.user,
        expiresAt: f.now.add(const Duration(hours: 1)),
        warmHandler: exchange,
      );
      await f.storage.setItem(
        key: SecureAuthCallbackIntentStorage.verifierStorageKey,
        value: 'fixture-verifier',
      );
      await owner.arm(intent);
      owner.markPreparationSettled(intent);
      final links = StreamController<Uri>(sync: true);
      final initial = Completer<Uri?>();
      final registered = Completer<void>();
      final service = DeepLinkService(
        initialLink: () => initial.future,
        incomingLinks: links.stream,
        registerScheme: () async {
          registered.complete();
        },
      );
      service.configureAuthCallbacks(owner);
      final initializing = service.initialize();
      await registered.future;
      final callback = Uri.parse(
        'unboundchat://auth-callback?state=${intent.callbackState}&code=fixture-code',
      );
      links.add(callback);
      await entered.future;
      initial.complete(callback);
      await _turn();
      expect(exchanges, 1);
      var finished = false;
      unawaited(
        initializing.then((_) {
          finished = true;
        }),
      );
      await _turn();
      expect(finished, isFalse);
      release.complete();
      await initializing;
      expect(
        await owner.outcome(intent),
        OwnedAuthCallbackDisposition.completed,
      );
      expect(exchanges, 1);
      await service.dispose();
      await links.close();
    },
  );

  test(
    'auth event before cold recovery retires durable form before publication',
    () async {
      final f = _Fixture();
      await f.recoveryReady();
      final owner = f.owner(
        (_, _) async => throw StateError('no exchange expected'),
      );
      final events = StreamController<AuthState>(sync: true);
      final links = StreamController<Uri>();
      final service = DeepLinkService(
        initialLink: () async => null,
        incomingLinks: links.stream,
        registerScheme: () async {},
      );
      service.configureAuthCallbacks(owner, authEvents: events.stream);
      events.add(const AuthState(AuthChangeEvent.tokenRefreshed, null));
      await service.initialize();
      expect(owner.recoveryAuthority, isNull);
      expect(await f.storage.readCallbackIntent(), isNull);
      expect(await f.storage.accessToken(), f.sdkSession);
      await service.dispose();
      await events.close();
      await links.close();
    },
  );

  test(
    'dispose joins actual held auth-event retirement before returning',
    () async {
      final f = _Fixture();
      await f.recoveryReady();
      final owner = f.owner(
        (_, _) async => throw StateError('no exchange expected'),
      );
      final events = StreamController<AuthState>(sync: true);
      final links = StreamController<Uri>();
      final service = DeepLinkService(
        initialLink: () async => null,
        incomingLinks: links.stream,
        registerScheme: () async {},
      );
      service.configureAuthCallbacks(owner, authEvents: events.stream);
      await service.initialize();
      expect(owner.recoveryAuthority, isNotNull);
      final entered = Completer<void>();
      final release = Completer<void>();
      f.secrets.beforeDelete = (key) async {
        if (key == SecureAuthCallbackIntentStorage.intentStorageKey) {
          entered.complete();
          await release.future;
        }
      };
      events.add(const AuthState(AuthChangeEvent.tokenRefreshed, null));
      expect(owner.recoveryAuthority, isNull);
      await entered.future;
      var disposed = false;
      final disposing = service.dispose().then((_) {
        disposed = true;
      });
      await _turn();
      expect(disposed, isFalse);
      release.complete();
      await disposing;
      expect(await f.storage.readCallbackIntent(), isNull);
      expect(await f.storage.accessToken(), f.sdkSession);
      await events.close();
      await links.close();
    },
  );
}
