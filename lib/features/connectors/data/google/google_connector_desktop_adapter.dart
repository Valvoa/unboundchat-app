// SPDX-License-Identifier: MIT
import 'package:googleapis_auth/googleapis_auth.dart' show AccessCredentials;

import '../../../../core/local_data/local_data_partition_controller.dart'
    show LocalDataWorkAdmissionException;
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

import 'google_connector_auth_models.dart';
import 'google_connector_sign_in_adapter.dart';
import 'google_desktop_oauth.dart';

/// Desktop connector credentials stay independent of application account auth.
final class GoogleConnectorDesktopAdapter
    implements
        GoogleConnectorSignInAdapter,
        GoogleConnectorAuthorizationLifecycle {
  GoogleConnectorDesktopAdapter({
    required this.oauth,
    required this.restoreGrant,
    required this.persistRefresh,
    required this.markGrantRefused,
    required this.cancellation,
    required this.requireCurrent,
    required this.serializeAuthorization,
  });

  final GoogleDesktopOAuth oauth;
  final Future<GoogleDesktopGrant?> Function(String) restoreGrant;
  final Future<void> Function(GoogleDesktopGrant) persistRefresh;

  /// Marks the account of a refused, still-current grant `auth_required`.
  /// Returns the rows written and, when none was, the reason.
  final Future<(int, String?)> Function(GoogleDesktopGrant refused)
  markGrantRefused;
  static int _nextRefusalOperationId = 0;
  final Future<void>? Function() cancellation;
  final void Function() requireCurrent;
  final Future<Map<String, String>?> Function(
    Future<Map<String, String>?> Function(),
  )
  serializeAuthorization;
  GoogleDesktopGrant? _grant;
  int _epoch = 0;
  bool _disposed = false;
  @override
  int get authorizationEpoch => _epoch;
  void _requireLive([int? epoch]) {
    requireCurrent();
    if (_disposed || (epoch != null && epoch != _epoch)) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _epoch++;
    _grant = null;
  }

  bool _refreshRequired = false;

  /// Captured provider response pending publication, or its restored grant.
  GoogleDesktopGrant? get grant => _grant;

  /// Restores the previous candidate after a failed publication transaction.
  void restoreCandidate(GoogleDesktopGrant? grant) {
    if (!identical(_grant, grant)) {
      _epoch++;
    }
    _grant = grant;
    _refreshRequired = false;
  }

  /// Captures the token and its refresh requirement before publication begins.
  void Function() captureCandidateRollback() {
    final previous = _grant;
    final refreshRequired = _refreshRequired;
    return () {
      if (_disposed) return;
      restoreCandidate(previous);
      _refreshRequired = refreshRequired;
    };
  }

  @override
  GoogleConnectorSignInIdentity? get currentIdentity {
    final grant = _grant;
    return _disposed || grant == null
        ? null
        : GoogleConnectorSignInIdentity(
            id: grant.id,
            email: grant.email,
            displayName: grant.name,
          );
  }

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    // The desktop public ID comes only from the dedicated build configuration.
    // The platform SDK's iOS/Web identity parameters are deliberately unused.
    _requireLive();
    if (oauth.clientId.isEmpty) {
      const failure = GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.authUnavailable,
      );
      // The same UI outcome also covers an unavailable browser or native SDK.
      // Preserve the actual missing build input without logging client IDs.
      AppLogger.instance.event(
        LogEvents.authConnectorActionFailed,
        fields: {
          'phase': LogValue.token('desktop_configuration'),
          'reason': LogValue.token('client_id_missing'),
          'errorRuntimeType': LogValue.errorType(failure),
          'errorCode': LogValue.errorCode(failure.errorCode),
        },
      );
      throw failure;
    }
  }

  @override
  bool supportsAuthenticate() => !_disposed && oauth.clientId.isNotEmpty;

  /// Resolves only the exact locally connected provider-account hash.
  @override
  Future<void> restoreAuthorization(List<String> scopes, String hash) =>
      restore(hash);

  Future<void> restore(String hash) async {
    final epoch = _epoch;
    _requireLive(epoch);
    if (currentIdentity?.providerAccountIdHash == hash) return;
    final grant = await restoreGrant(hash);
    _requireLive(epoch);
    if (_grant?.id != grant?.id) {
      _epoch++;
    }
    _grant = grant;
    _requireIdentity(hash);
  }

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) => authenticateForConsent(scopeHint, null);

  /// Checks the returned identity before adopting replacement credentials.
  Future<GoogleConnectorSignInIdentity> authenticateForConsent(
    List<String> scopes,
    String? expectedHash,
  ) async {
    final epoch = _epoch;
    _requireLive(epoch);
    final grant = await oauth.authorize(scopes, cancellation: cancellation());
    _requireLive(epoch);
    final identity = GoogleConnectorSignInIdentity(
      id: grant.id,
      email: grant.email,
      displayName: grant.name,
    );
    if (expectedHash != null &&
        identity.providerAccountIdHash != expectedHash) {
      throw const GoogleConnectorConsentException.accountMismatch();
    }
    _epoch++;
    _grant = grant;
    _refreshRequired = false;
    return identity;
  }

  /// A real API 401 requires a fresh token rather than replaying stale headers.
  @override
  Future<void> clearAuthorizationToken(String accessToken) async {
    _requireLive();
    // Revoke only the originally rejected cached token. A late old 401 may
    // not invalidate a replacement published by another admitted caller.
    if (_grant?.credentials.accessToken.data == accessToken) {
      _refreshRequired = true;
    }
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    final epoch = _epoch;
    _requireLive(epoch);
    return serializeAuthorization(
      () => _authorizationHeaders(scopes, expectedProviderAccountIdHash, epoch),
    );
  }

  Future<Map<String, String>?> _authorizationHeaders(
    List<String> scopes,
    String? expectedProviderAccountIdHash,
    int epoch,
  ) async {
    _requireLive(epoch);
    _requireIdentity(expectedProviderAccountIdHash);
    final grant = _grant;
    if (grant == null) return null;
    final missing = scopes
        .where((s) => !grant.credentials.scopes.contains(s))
        .toList();
    if (missing.isNotEmpty) {
      throw GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.scopeMissing,
        requiredScopes: scopes,
        missingScopes: missing,
      );
    }
    if (_refreshRequired ||
        grant.credentials.accessToken.expiry.isBefore(
          DateTime.now().toUtc().add(const Duration(seconds: 30)),
        )) {
      final AccessCredentials credentials;
      try {
        credentials = await oauth.refresh(
          grant.credentials,
          cancellation: cancellation(),
        );
      } on GoogleDesktopGrantRefusedException catch (error, stack) {
        // Only the grant this adapter still holds may mark its account.
        if (!_disposed && epoch == _epoch && identical(_grant, grant)) {
          await _markRefused(grant);
        }
        Error.throwWithStackTrace(error, stack);
      }
      _requireLive(epoch);
      _requireIdentity(expectedProviderAccountIdHash);
      final lost = scopes
          .where((scope) => !credentials.scopes.contains(scope))
          .toList();
      if (lost.isNotEmpty) {
        throw GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.scopeMissing,
          requiredScopes: scopes,
          missingScopes: lost,
        );
      }
      final refreshed = GoogleDesktopGrant(
        AccessCredentials(
          credentials.accessToken,
          credentials.refreshToken,
          List.unmodifiable(
            grant.credentials.scopes.where(credentials.scopes.contains),
          ),
          idToken: credentials.idToken,
        ),
        grant.id,
        grant.email,
        grant.name,
      );
      await persistRefresh(refreshed);
      _requireLive(epoch);
      _grant = refreshed;
      _refreshRequired = false;
    }
    return {'Authorization': 'Bearer ${_grant!.credentials.accessToken.data}'};
  }

  /// Runs one logged marking. Only a cancellation propagates: a storage
  /// failure is reported and the caller rethrows Google's refusal.
  Future<void> _markRefused(GoogleDesktopGrant grant) async {
    final operation = {
      'phase': LogValue.token('desktop_grant_refused'),
      'operationId': LogValue.count(++_nextRefusalOperationId),
    };
    final elapsed = Stopwatch()..start();
    Map<String, LogValue> ended() => {
      ...operation,
      'durationMs': LogValue.elapsed(elapsed.elapsed),
    };
    AppLogger.instance.event(
      LogEvents.authConnectorActionStarted,
      fields: operation,
    );
    try {
      final (rowCount, reason) = await markGrantRefused(grant);
      AppLogger.instance.event(
        LogEvents.authConnectorActionOk,
        fields: {
          ...ended(),
          'rowCount': LogValue.count(rowCount),
          if (reason != null) 'reason': LogValue.token(reason),
        },
      );
    } on Object catch (error) {
      final cancelled =
          error is LocalDataWorkAdmissionException ||
          error is GoogleConnectorOperationCancelledException;
      AppLogger.instance.event(
        cancelled
            ? LogEvents.authConnectorActionCancelled
            : LogEvents.authConnectorActionFailed,
        fields: {...ended(), 'errorRuntimeType': LogValue.errorType(error)},
        error: cancelled
            ? error
            : const GoogleConnectorAuthException(
                type: GoogleConnectorAuthErrorType.providerError,
              ),
      );
      // The rolled-back transaction changed no row.
      if (cancelled) rethrow;
    }
  }

  void _requireIdentity(String? hash) {
    if (hash != null && currentIdentity?.providerAccountIdHash != hash) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
  }

  @override
  Future<void> disconnect() async {
    _requireLive();
    final grant = _grant;
    _epoch++;
    // Local deletion belongs to the account service. Revocation failures are
    // returned so that its existing local-cleanup path can still run.
    try {
      if (grant != null) {
        await oauth.revoke(grant.credentials, cancellation: cancellation());
      }
    } finally {
      _grant = null;
    }
  }
}
