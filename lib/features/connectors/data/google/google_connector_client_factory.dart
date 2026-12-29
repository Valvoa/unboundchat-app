// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'package:googleapis_auth/googleapis_auth.dart' show AccessCredentials;
import 'package:url_launcher/url_launcher.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../domain/models/connector_models.dart';
import '../../domain/models/connector_secret_models.dart';
import '../repositories/connector_metadata_repository.dart';
import '../repositories/connector_secure_account_store.dart';
import 'google_connector_desktop_adapter.dart';
import 'google_desktop_oauth.dart';

import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:googleapis/calendar/v3.dart' as google_calendar;
import 'package:googleapis/drive/v3.dart' as google_drive;
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:http/http.dart' as http;

import '../../../../services/sync/google_sign_in_initialization.dart';
import '../../../../shared/providers/google_auth_capabilities_provider.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/failure_diagnostics.dart';
import '../../domain/google_connector_scope_registry.dart';
import 'google_connector_auth_models.dart';

import 'google_connector_sign_in_adapter.dart';

export 'google_connector_sign_in_adapter.dart';
part 'google_connector_refreshing_auth_client.dart';
part 'google_connector_native_adapter.dart';
part 'google_connector_desktop_ownership.dart';

final googleConnectorClientFactoryProvider =
    Provider<GoogleConnectorClientFactory>((ref) {
      final factory =
          !kIsWeb &&
              (defaultTargetPlatform == TargetPlatform.windows ||
                  defaultTargetPlatform == TargetPlatform.linux)
          ? GoogleConnectorClientFactory._desktop(
              database: ref.watch(databaseProvider),
              secrets: ref.watch(connectorSecureAccountStoreProvider),
              metadata: ref.watch(connectorMetadataRepositoryProvider),
              barrier: ref.watch(localDataWorkAdmissionBarrierProvider),
              identity: ref.watch(localDataIdentityProvider),
            )
          : GoogleConnectorClientFactory(
              googleSignInPort: ref.watch(googleSignInPortProvider),
            );
      ref.onDispose(factory.dispose);
      return factory;
    });

class GoogleConnectorClientFactory {
  GoogleConnectorClientFactory({
    GoogleConnectorSignInAdapter? signInAdapter,
    GoogleSignInPort? googleSignInPort,
    @visibleForTesting GoogleSignInInitialization? googleSignInInitialization,
    http.Client Function()? httpClientFactory,
  }) : _signInAdapter =
           signInAdapter ??
           GoogleSignInConnectorAdapter(
             googleSignInPort: googleSignInPort,
             googleSignInInitialization: googleSignInInitialization,
           ),
       _httpClientFactory = httpClientFactory ?? http.Client.new;

  GoogleConnectorClientFactory._desktop({
    required AppDatabase database,
    required ConnectorSecureAccountStore secrets,
    required ConnectorMetadataRepository metadata,
    required LocalDataWorkAdmissionBarrier barrier,
    required LocalDataIdentity identity,
    GoogleDesktopOAuth? oauth,
    http.Client Function()? httpClientFactory,
  }) : _httpClientFactory = httpClientFactory ?? http.Client.new {
    _desktopDatabase = database;
    _desktopAuthority = _DesktopConnectorAuthority(
      secrets,
      metadata,
      barrier,
      identity,
    );
    _signInAdapter = GoogleConnectorDesktopAdapter(
      oauth:
          oauth ??
          GoogleDesktopOAuth(
            clientId: const String.fromEnvironment(
              'GOOGLE_CONNECTOR_DESKTOP_CLIENT_ID',
            ),
            openBrowser: (uri) =>
                launchUrl(uri, mode: LaunchMode.externalApplication),
          ),
      restoreGrant: _restoreDesktopGrant,
      persistRefresh: _persistDesktopRefresh,
      markGrantRefused: _markDesktopGrantRefused,
      requireCurrent: requireDesktopCurrent,
      serializeAuthorization: (action) => withAccountPublication(action),
      cancellation: () {
        final owner = Zone.current[_desktopOwnerKey];
        return owner is _DesktopConnectorOwner ? owner.cancelled.future : null;
      },
    );
  }

  /// Creates a desktop owner with local synthetic transports for focused tests.
  @visibleForTesting
  factory GoogleConnectorClientFactory.forDesktop({
    required AppDatabase database,
    required ConnectorSecureAccountStore secrets,
    required ConnectorMetadataRepository metadata,
    required LocalDataWorkAdmissionBarrier barrier,
    required LocalDataIdentity identity,
    required GoogleDesktopOAuth oauth,
    http.Client Function()? httpClientFactory,
  }) => GoogleConnectorClientFactory._desktop(
    database: database,
    secrets: secrets,
    metadata: metadata,
    barrier: barrier,
    identity: identity,
    oauth: oauth,
    httpClientFactory: httpClientFactory,
  );

  late final GoogleConnectorSignInAdapter _signInAdapter;
  _DesktopConnectorAuthority? _desktopAuthority;
  AppDatabase? _desktopDatabase;
  Future<void> _nativeConsentPublication = Future.value();
  final _desktopClients = <GoogleConnectorRefreshingAuthClient>{};
  final http.Client Function() _httpClientFactory;
  Future<void>? _initialization;
  int _generation = 0;
  bool _disposed = false;
  bool _disconnecting = false;
  Future<void>? _disconnectFuture;
  final _clients = <GoogleConnectorRefreshingAuthClient>{};

  void _requireCurrent(int generation, {bool disconnectOwner = false}) {
    if (_disposed ||
        generation != _generation ||
        (_disconnecting && !disconnectOwner)) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    requireDesktopCurrent();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _generation++;
    _cancelDesktopOwners();
    for (final client in _clients.toList()) {
      client.close();
    }
    _clients.clear();
    final adapter = _signInAdapter;
    if (adapter is GoogleConnectorAuthorizationLifecycle) {
      (adapter as GoogleConnectorAuthorizationLifecycle).dispose();
    }
  }

  bool get usesDesktopOAuth => _desktopAdapter != null;

  /// Serializes explicit consent and disconnect through metadata publication.
  Future<T> withConsentPublication<T>(
    Future<T> Function() action, {
    bool reportsAdmissionRefusal = false,
  }) async {
    if (usesDesktopOAuth) {
      return withAccountPublication(
        action,
        reportsAdmissionRefusal: reportsAdmissionRefusal,
      );
    }
    return _runNativeConsentOwner(action);
  }

  Future<T> _runNativeConsentOwner<T>(Future<T> Function() action) async {
    final previous = _nativeConsentPublication;
    final settled = Completer<void>();
    _nativeConsentPublication = settled.future;
    await previous;
    try {
      return await action();
    } finally {
      settled.complete();
    }
  }

  /// [expectedProviderAccountIdHash] is omitted only while connecting an
  /// account whose identity has not been persisted yet. Typed API clients
  /// require it for every operation against an existing account row.
  Future<GoogleConnectorAuthorizedSession> authorize({
    required Iterable<GoogleConnectorOperation> operations,
    required GoogleConnectorAuthMode mode,
    Iterable<String>? knownGrantedScopes,
    String? expectedProviderAccountIdHash,
    bool bindingConsent = false,
  }) => withAccountPublication(
    () => _runDesktopOwner(
      () => _authorize(
        operations: operations,
        mode: mode,
        knownGrantedScopes: knownGrantedScopes,
        expectedProviderAccountIdHash: expectedProviderAccountIdHash,
        bindingConsent: bindingConsent,
      ),
    ),
  );

  Future<GoogleConnectorAuthorizedSession> _authorize({
    required Iterable<GoogleConnectorOperation> operations,
    required GoogleConnectorAuthMode mode,
    Iterable<String>? knownGrantedScopes,
    String? expectedProviderAccountIdHash,
    required bool bindingConsent,
    _CalendarScopeReadback? calendarReadback,
  }) async {
    final generation = _generation;
    _requireCurrent(generation);
    final requiredScopes = requiredGoogleConnectorScopesForOperations(
      operations,
    );
    if (requiredScopes.isEmpty) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.scopeMissing,
      );
    }

    final knownScopeResult = knownGrantedScopes == null
        ? null
        : checkRequiredGoogleConnectorScopes(
            grantedScopes: knownGrantedScopes,
            operations: operations,
          );
    if (knownScopeResult != null && !knownScopeResult.hasRequiredScopes) {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.scopeMissing,
        requiredScopes: knownScopeResult.requiredScopes,
        missingScopes: knownScopeResult.missingScopes,
      );
    }

    try {
      await _ensureInitialized();
      _requireCurrent(generation);
      final lifecycle = _signInAdapter is GoogleConnectorAuthorizationLifecycle
          ? _signInAdapter as GoogleConnectorAuthorizationLifecycle
          : null;
      if ((!mode.allowsUserInteraction ||
              (_desktopAdapter != null && !bindingConsent)) &&
          expectedProviderAccountIdHash != null &&
          lifecycle != null) {
        await lifecycle.restoreAuthorization(
          requiredScopes,
          expectedProviderAccountIdHash,
        );
        _requireCurrent(generation);
      }

      final adapter = _signInAdapter;
      GoogleConnectorSignInIdentity? identity = adapter.currentIdentity;
      Map<String, String>? headers;
      int? nativeConsentEpoch;
      if (mode.allowsUserInteraction) {
        if (!adapter.supportsAuthenticate()) {
          throw GoogleConnectorAuthException(
            type: GoogleConnectorAuthErrorType.authUnavailable,
            requiredScopes: requiredScopes,
          );
        }
        if (adapter is GoogleSignInConnectorAdapter &&
            (bindingConsent || expectedProviderAccountIdHash != null)) {
          final consent = await adapter._authorizeConsent(
            requiredScopes,
            expectedProviderAccountIdHash,
          );
          headers = consent.headers;
          identity = consent.identity;
          nativeConsentEpoch = consent.epoch;
        } else if (bindingConsent && adapter is GoogleConnectorDesktopAdapter) {
          identity = await adapter.authenticateForConsent(
            requiredScopes,
            expectedProviderAccountIdHash,
          );
        } else {
          identity = await adapter.authenticate(scopeHint: requiredScopes);
        }
      }
      _requireCurrent(generation);
      if (bindingConsent &&
          mode.allowsUserInteraction &&
          expectedProviderAccountIdHash != null &&
          identity?.providerAccountIdHash != expectedProviderAccountIdHash) {
        throw const GoogleConnectorConsentException.accountMismatch();
      }
      _requireExpectedIdentity(identity, expectedProviderAccountIdHash);
      final authorizationEpoch =
          nativeConsentEpoch ?? lifecycle?.authorizationEpoch;
      final authorizedAccountHash =
          expectedProviderAccountIdHash ??
          (bindingConsent ? identity?.providerAccountIdHash : null);

      if (nativeConsentEpoch == null) {
        headers = await adapter.authorizationHeaders(
          requiredScopes,
          promptIfNecessary: mode.allowsUserInteraction,
          expectedProviderAccountIdHash: authorizedAccountHash,
        );
      }
      _requireCurrent(generation);
      if (lifecycle != null &&
          lifecycle.authorizationEpoch != authorizationEpoch) {
        throw const GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.notConnected,
        );
      }
      if (headers == null) {
        if (bindingConsent && mode.allowsUserInteraction) {
          throw GoogleConnectorConsentException.partialGrant(
            requiredScopes: requiredScopes,
            missingScopes: requiredScopes,
          );
        }
        throw GoogleConnectorAuthException(
          type: mode.allowsUserInteraction
              ? GoogleConnectorAuthErrorType.scopeMissing
              : GoogleConnectorAuthErrorType.notConnected,
          requiredScopes: requiredScopes,
          missingScopes: requiredScopes,
        );
      }
      _requireExpectedIdentity(
        _signInAdapter.currentIdentity,
        authorizedAccountHash,
      );

      if (_clients.length >= 32) {
        throw const GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.authUnavailable,
        );
      }
      late final GoogleConnectorRefreshingAuthClient client;
      void Function()? removeClientHook;
      client = GoogleConnectorRefreshingAuthClient(
        authAdapter: _signInAdapter,
        scopes: requiredScopes,
        headers: headers,
        expectedProviderAccountIdHash: authorizedAccountHash,
        inner: _httpClientFactory(),
        runRefresh: calendarReadback?.run,
        onClose: () {
          removeClientHook?.call();
          _clients.remove(client);
          _desktopClients.remove(client);
        },
        isCurrent: () =>
            !_disposed &&
            !_disconnecting &&
            generation == _generation &&
            (lifecycle == null ||
                lifecycle.authorizationEpoch == authorizationEpoch),
      );
      _clients.add(client);
      http.Client exposedClient = client;
      if (_desktopAdapter != null) {
        _desktopClients.add(client);
        try {
          removeClientHook = _desktopAuthority!.barrier.addCloseHook(() async {
            client.close();
          });
        } catch (error) {
          client.close();
          rethrow;
        }
        exposedClient = _DesktopOwnedHttpClient(this, client);
      }
      return GoogleConnectorAuthorizedSession(
        client: exposedClient,
        requiredScopes: requiredScopes,
        // Enrollment exposes only the displayed grant. Passive desktop
        // sessions also have scope readback for the full existing grant.
        grantedScopes: bindingConsent
            ? requiredScopes
            : desktopGrantedScopes ?? requiredScopes,
        account: identity?.toAccountInfo(),
        requireCurrent: () {
          _requireCurrent(generation);
          if (lifecycle != null &&
              lifecycle.authorizationEpoch != authorizationEpoch) {
            throw const GoogleConnectorConsentException.stalePlan();
          }
        },
      );
    } on GoogleConnectorAuthException {
      rethrow;
    } on LocalDataWorkAdmissionException {
      rethrow;
    } on GoogleConnectorOperationCancelledException {
      rethrow;
    } on GoogleAuthException catch (e) {
      if (bindingConsent && e.code == GoogleAuthErrorCode.userMismatch) {
        throw const GoogleConnectorConsentException.accountMismatch();
      }
      throw GoogleConnectorAuthException(
        type: _mapGoogleAuthException(e),
        requiredScopes: requiredScopes,
      );
    } on TimeoutException {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.transientNetwork,
        requiredScopes: requiredScopes,
      );
    } on http.ClientException {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.transientNetwork,
        requiredScopes: requiredScopes,
      );
    } on PlatformException {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.authUnavailable,
        requiredScopes: requiredScopes,
      );
    } on UnsupportedError {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.authUnavailable,
        requiredScopes: requiredScopes,
      );
    } catch (_) {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.providerError,
        requiredScopes: requiredScopes,
      );
    }
  }

  Future<GoogleConnectorAuthorizedApi<google_drive.DriveApi>> driveApi({
    required Iterable<GoogleConnectorOperation> operations,
    required GoogleConnectorAuthMode mode,
    required String expectedProviderAccountIdHash,
    Iterable<String>? knownGrantedScopes,
  }) async {
    final session = await authorize(
      operations: operations,
      mode: mode,
      knownGrantedScopes: knownGrantedScopes,
      expectedProviderAccountIdHash: expectedProviderAccountIdHash,
    );
    return GoogleConnectorAuthorizedApi(
      api: google_drive.DriveApi(session.client),
      session: session,
    );
  }

  Future<GoogleConnectorAuthorizedApi<google_gmail.GmailApi>> gmailApi({
    required Iterable<GoogleConnectorOperation> operations,
    required GoogleConnectorAuthMode mode,
    required String expectedProviderAccountIdHash,
    Iterable<String>? knownGrantedScopes,
  }) async {
    final session = await authorize(
      operations: operations,
      mode: mode,
      knownGrantedScopes: knownGrantedScopes,
      expectedProviderAccountIdHash: expectedProviderAccountIdHash,
    );
    return GoogleConnectorAuthorizedApi(
      api: google_gmail.GmailApi(session.client),
      session: session,
    );
  }

  Future<GoogleConnectorAuthorizedApi<google_calendar.CalendarApi>>
  calendarApi({
    required Iterable<GoogleConnectorOperation> operations,
    required GoogleConnectorAuthMode mode,
    required String expectedProviderAccountIdHash,
    Iterable<String>? knownGrantedScopes,
    ({ConnectorMetadataRepository repository, String accountUuid})? account,
  }) async {
    final adapter = _signInAdapter;
    final GoogleConnectorAuthorizedSession session;
    if (account != null &&
        mode == GoogleConnectorAuthMode.passive &&
        adapter is GoogleSignInConnectorAdapter &&
        adapter._isAndroid) {
      final readback = _CalendarScopeReadback(
        this,
        account.repository,
        account.accountUuid,
        expectedProviderAccountIdHash,
      );
      session = await readback.run(
        () => _authorize(
          operations: operations,
          mode: mode,
          knownGrantedScopes: knownGrantedScopes,
          expectedProviderAccountIdHash: expectedProviderAccountIdHash,
          bindingConsent: false,
          calendarReadback: readback,
        ),
      );
    } else {
      session = await authorize(
        operations: operations,
        mode: mode,
        knownGrantedScopes: knownGrantedScopes,
        expectedProviderAccountIdHash: expectedProviderAccountIdHash,
      );
    }
    return GoogleConnectorAuthorizedApi(
      api: google_calendar.CalendarApi(session.client),
      session: session,
    );
  }

  Future<GoogleConnectorAuthorizedApi<google_people.PeopleServiceApi>>
  peopleApi({
    required Iterable<GoogleConnectorOperation> operations,
    required GoogleConnectorAuthMode mode,
    required String expectedProviderAccountIdHash,
    Iterable<String>? knownGrantedScopes,
  }) async {
    final session = await authorize(
      operations: operations,
      mode: mode,
      knownGrantedScopes: knownGrantedScopes,
      expectedProviderAccountIdHash: expectedProviderAccountIdHash,
    );
    return GoogleConnectorAuthorizedApi(
      api: google_people.PeopleServiceApi(session.client),
      session: session,
    );
  }

  Future<void> disconnect() {
    final pending = _disconnectFuture;
    if (pending != null) return pending;
    _requireCurrent(_generation);
    final generation = ++_generation;
    _disconnecting = true;
    for (final client in _clients.toList()) {
      client.close();
    }
    _clients.clear();
    return _disconnectFuture =
        _runDesktopOwner(() => _disconnectOwned(generation)).whenComplete(() {
          _disconnecting = false;
          _disconnectFuture = null;
        });
  }

  Future<void> _disconnectOwned(int generation) async {
    await _closeDesktopSessions();
    await _ensureInitialized();
    _requireCurrent(generation, disconnectOwner: true);
    await _signInAdapter.disconnect();
    _requireCurrent(generation, disconnectOwner: true);
  }

  Future<void> _ensureInitialized() {
    final pending = _initialization;
    if (pending != null) return pending;
    late final Future<void> owned;
    owned = _signInAdapter
        .initialize(
          clientId: GoogleSignInInitialization.iosClientIdForCurrentPlatform,
          serverClientId:
              GoogleSignInInitialization.serverClientIdForSelectedProfile,
        )
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            // A facade freshness rejection is retryable. The shared SDK initializer
            // still retains its own actual setup result, including setup failure.
            if (identical(_initialization, owned)) _initialization = null;
            Error.throwWithStackTrace(error, stack);
          },
        );
    return _initialization = owned;
  }
}

extension on GoogleAccount {
  GoogleConnectorSignInIdentity toConnectorIdentity() {
    return GoogleConnectorSignInIdentity(
      id: id,
      email: email,
      displayName: displayName,
    );
  }
}

extension on GoogleConnectorSignInIdentity {
  GoogleConnectorAccountInfo toAccountInfo() {
    return GoogleConnectorAccountInfo(
      providerAccountIdHash: providerAccountIdHash,
      displayEmail: _safeDisplayText(email, 254),
      displayName: _safeDisplayText(displayName, 255),
    );
  }
}

void _requireExpectedIdentity(
  GoogleConnectorSignInIdentity? identity,
  String? expectedProviderAccountIdHash,
) {
  if (expectedProviderAccountIdHash == null) return;
  if (identity?.providerAccountIdHash == expectedProviderAccountIdHash) return;
  throw const GoogleConnectorAuthException(
    type: GoogleConnectorAuthErrorType.notConnected,
  );
}

GoogleConnectorAuthErrorType _mapGoogleAuthException(
  GoogleAuthException exception,
) {
  return switch (exception.code) {
    GoogleAuthErrorCode.canceled || GoogleAuthErrorCode.interrupted =>
      GoogleConnectorAuthErrorType.userCancelled,
    GoogleAuthErrorCode.uiUnavailable ||
    GoogleAuthErrorCode.clientConfigurationError ||
    GoogleAuthErrorCode.providerConfigurationError =>
      GoogleConnectorAuthErrorType.authUnavailable,
    GoogleAuthErrorCode.unknownError || GoogleAuthErrorCode.userMismatch =>
      GoogleConnectorAuthErrorType.providerError,
  };
}

String? _safeDisplayText(String? value, int maxChars) {
  if (value == null) return null;
  final normalized = value.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (normalized.isEmpty || normalized.length > maxChars) return null;
  if (RegExp(r'https?://\S+', caseSensitive: false).hasMatch(normalized)) {
    return null;
  }
  final lower = normalized.toLowerCase();
  if (lower.contains('bearer ') ||
      lower.contains('access_token') ||
      lower.contains('refresh_token') ||
      lower.startsWith('ya29.')) {
    return null;
  }
  return normalized;
}

/// Serializes live Android Calendar refusal with successful consent. A stale
/// session cannot invalidate a grant published by a later consent operation.
class _CalendarScopeReadback {
  const _CalendarScopeReadback(
    this.factory,
    this.repository,
    this.accountUuid,
    this.accountHash,
  );

  final GoogleConnectorClientFactory factory;
  final ConnectorMetadataRepository repository;
  final String accountUuid;
  final String accountHash;

  Future<T> run<T>(Future<T> Function() action) =>
      factory._runNativeConsentOwner(() async {
        final generation = factory._generation;
        try {
          return await action();
        } on _AndroidScopeReadbackRefusal catch (refusal) {
          factory._requireCurrent(generation);
          await repository.removeRefusedGoogleCalendarScopes(
            accountUuid: accountUuid,
            providerAccountIdHash: accountHash,
            missingScopes: refusal.missingScopes,
          );
          // The Calendar result mapping reports the original scope refusal.
          rethrow;
        }
      });
}
