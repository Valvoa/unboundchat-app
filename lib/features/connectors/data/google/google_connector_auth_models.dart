// SPDX-License-Identifier: MIT
import 'package:http/http.dart' as http;

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/log_fields.dart';

enum GoogleConnectorAuthMode {
  passive,
  interactive;

  bool get allowsUserInteraction => this == GoogleConnectorAuthMode.interactive;
}

enum GoogleConnectorAuthErrorType {
  notConnected,
  scopeMissing,
  userCancelled,
  authUnavailable,
  transientNetwork,
  providerError;

  String get storageValue {
    return switch (this) {
      GoogleConnectorAuthErrorType.notConnected => 'not_connected',
      GoogleConnectorAuthErrorType.scopeMissing => 'scope_missing',
      GoogleConnectorAuthErrorType.userCancelled => 'user_cancelled',
      GoogleConnectorAuthErrorType.authUnavailable => 'auth_unavailable',
      GoogleConnectorAuthErrorType.transientNetwork => 'transient_network',
      GoogleConnectorAuthErrorType.providerError => 'provider_error',
    };
  }
}

class GoogleConnectorAuthException with LoggableError implements Exception {
  const GoogleConnectorAuthException({
    required this.type,
    this.requiredScopes = const [],
    this.missingScopes = const [],
  });

  final GoogleConnectorAuthErrorType type;
  final List<String> requiredScopes;
  final List<String> missingScopes;

  @override
  String get errorCode => switch (type) {
    GoogleConnectorAuthErrorType.notConnected =>
      AppErrorCode.connectorGoogleAuthNotConnected,
    GoogleConnectorAuthErrorType.scopeMissing =>
      AppErrorCode.connectorGoogleAuthScopeMissing,
    GoogleConnectorAuthErrorType.userCancelled =>
      AppErrorCode.connectorGoogleAuthUserCancelled,
    GoogleConnectorAuthErrorType.authUnavailable =>
      AppErrorCode.connectorGoogleAuthUnavailable,
    GoogleConnectorAuthErrorType.transientNetwork =>
      AppErrorCode.connectorGoogleAuthTransientNetwork,
    GoogleConnectorAuthErrorType.providerError =>
      AppErrorCode.connectorGoogleAuthProviderError,
  };

  @override
  Map<String, LogValue> get fields => {'authErrorType': LogValue.name(type)};

  @override
  String toString() => 'GoogleConnectorAuthException(${type.storageValue})';
}

enum GoogleConnectorConsentFailure { accountMismatch, partialGrant, stalePlan }

/// Interactive consent failed before the account grant could be published.
final class GoogleConnectorConsentException
    extends GoogleConnectorAuthException {
  const GoogleConnectorConsentException.accountMismatch()
    : failure = GoogleConnectorConsentFailure.accountMismatch,
      super(type: GoogleConnectorAuthErrorType.notConnected);

  const GoogleConnectorConsentException.partialGrant({
    required super.requiredScopes,
    required super.missingScopes,
  }) : failure = GoogleConnectorConsentFailure.partialGrant,
       super(type: GoogleConnectorAuthErrorType.scopeMissing);

  const GoogleConnectorConsentException.stalePlan()
    : failure = GoogleConnectorConsentFailure.stalePlan,
      super(type: GoogleConnectorAuthErrorType.notConnected);

  final GoogleConnectorConsentFailure failure;

  @override
  Map<String, LogValue> get fields => {
    ...super.fields,
    'consentFailure': LogValue.name(failure),
  };
}

class GoogleConnectorOperationCancelledException
    with LoggableError
    implements Exception {
  const GoogleConnectorOperationCancelledException();

  @override
  String get errorCode => AppErrorCode.connectorGoogleOperationCancelled;

  @override
  String toString() => 'GoogleConnectorOperationCancelledException';
}

Future<T> abortGoogleConnectorOperationOnCancellation<T>({
  required Future<T> operation,
  required Future<void>? cancellationSignal,
  required void Function() abort,
}) {
  if (cancellationSignal == null) return operation;

  Future<T> cancelOperation() async {
    await cancellationSignal;
    abort();
    throw const GoogleConnectorOperationCancelledException();
  }

  return Future.any<T>([operation, cancelOperation()]);
}

class GoogleConnectorAccountInfo {
  const GoogleConnectorAccountInfo({
    required this.providerAccountIdHash,
    this.displayEmail,
    this.displayName,
  });

  final String providerAccountIdHash;
  final String? displayEmail;
  final String? displayName;
}

class GoogleConnectorAuthorizedSession {
  const GoogleConnectorAuthorizedSession({
    required this.client,
    required this.requiredScopes,
    required this.grantedScopes,
    this.account,
    void Function()? requireCurrent,
  }) : _requireCurrent = requireCurrent;

  final http.Client client;
  final List<String> requiredScopes;
  final List<String> grantedScopes;
  final GoogleConnectorAccountInfo? account;
  final void Function()? _requireCurrent;

  void requireCurrent() => _requireCurrent?.call();

  void close() => client.close();
}

class GoogleConnectorAuthorizedApi<T> {
  const GoogleConnectorAuthorizedApi({
    required this.api,
    required this.session,
  });

  final T api;
  final GoogleConnectorAuthorizedSession session;

  void close() => session.close();
}
