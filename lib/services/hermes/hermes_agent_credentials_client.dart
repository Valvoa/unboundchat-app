// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io' show HttpException, SocketException, WebSocketException;

import '../../core/errors/exceptions.dart';
import '../../core/async/bounded.dart';
import '../e2e/protocol/protocol.dart'
    show hex, randomBytes, E2eDecodeException;
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_agent_credentials_wire.dart';

export 'hermes_agent_credentials_wire.dart';

/// Only a current Encrypted-mode runtime may implement this port.
typedef AgentCredentialsRequest =
    Future<Map<String, dynamic>> Function(
      Map<String, dynamic> body, {
      String? requestId,
    });
typedef AgentCredentialsDiagnostic =
    void Function(LogEvent event, {required Map<String, LogValue> fields});

/// Make once for a new mutation. Keep this ID for each retry of that mutation.
String newAgentCredentialsRequestId() => hex(randomBytes(16));

// A reply applied inside its request can name the command without retaining
// request bodies, keys, or a global map of active requests.
const _credentialsCommandZone = #credentialsCommand;
const _credentialsAdmissionZone = #credentialsAdmission;

/// Keep a handoff's cancellation/account fence across helper reads and queued
/// requests. The shared runtime retains its own independent reader lifetime.
Future<T> runAgentCredentialsAdmission<T>(
  void Function() requireCurrent,
  Future<T> Function() action,
) async {
  final admission = _CredentialsAdmission(requireCurrent);
  try {
    return await runZoned(
      action,
      zoneValues: {_credentialsAdmissionZone: admission},
    );
  } finally {
    // A shared runtime may inherit this Zone while opening. It must not retain
    // the retired handoff through its long-lived periodic wake timer.
    admission.check = null;
  }
}

final class _CredentialsAdmission {
  _CredentialsAdmission(this.check);
  void Function()? check;
}

/// Called again at queue admission, before any credential ciphertext is saved.
void requireAgentCredentialsAdmission() {
  final check =
      (Zone.current[_credentialsAdmissionZone] as _CredentialsAdmission?)
          ?.check;
  if (check != null) _requireCredentialsOwner(check);
}

// Classify ownership failures at the fence, before unrelated storage or
// transport work can throw the same broad Dart error type.
void _requireCredentialsOwner(void Function() check) {
  try {
    check();
  } on StateError catch (error) {
    throw HermesRuntimeNotReadyException(error);
  }
}

/// Platform-neutral data client. It owns no widget, token cache or durable key.
final class HermesAgentCredentialsClient {
  HermesAgentCredentialsClient({
    required this.request,
    required this.readOpenRouterKey,
    required this.requireCurrent,
    required this.encryptedConnectorAvailable,
    this.isAdministrator,
    this.onMutationApplied,
    AgentCredentialsDiagnostic? diagnostic,
  }) : diagnostic = diagnostic ?? _record;
  final AgentCredentialsRequest request;
  final Future<String?> Function() readOpenRouterKey;
  final void Function() requireCurrent;
  final bool Function() encryptedConnectorAvailable;
  final Future<bool> Function()? isAdministrator;
  final AgentCredentialsDiagnostic diagnostic;

  /// Account-fenced invalidation owned by the existing status provider.
  final void Function()? onMutationApplied;

  /// Boot pairing pins the route before its asynchronous registry read settles.
  /// Wait on admission only; no key is read or command sent while it is absent.
  Future<void> waitUntilReady({
    Duration within = const Duration(seconds: 20),
  }) async {
    var active = true;
    try {
      await _run(AgentCredentialOperation.readiness, () async {
        while (active) {
          _requireCredentialsOwner(requireCurrent);
          if (encryptedConnectorAvailable()) {
            _admit();
            return;
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      }, within: within);
    } finally {
      active = false;
    }
  }

  void _admit() {
    _requireCredentialsOwner(requireCurrent);
    requireAgentCredentialsAdmission();
    if (!encryptedConnectorAvailable()) {
      throw const AgentCredentialsException(
        AgentCredentialsFailure.encryptedConnectorRequired,
      );
    }
  }

  Future<Map<String, dynamic>> _send(
    Map<String, dynamic> body, {
    String? requestId,
  }) async {
    _admit();
    validateAgentCredentialsRequest(body);
    if (body['command'] == 'set_api_key') {
      // An older trusted connector may retain unknown request bodies. Prove
      // extension support with a secret-free probe before transferring a key.
      final catalog = await _request({'command': 'providers'});
      _admit();
      _validateReply(catalog, 'providers_shape');
      if (catalog['command'] != 'providers' ||
          !(catalog['providers'] as List).any(
            (p) =>
                p['provider'] == body['provider'] &&
                (p['auth_types'] as List).contains('api_key'),
          )) {
        throw const AgentCredentialsException(
          AgentCredentialsFailure.unsupportedProvider,
        );
      }
    }
    final result = await _request(body, requestId: requestId);
    _validateReply(result, 'result_shape');
    if (body['command'] != result['command'] ||
        body.containsKey('session') && body['session'] != result['session']) {
      throw const AgentCredentialsException(
        AgentCredentialsFailure.invalidShape,
      );
    }
    final oauth = const {
      'oauth_poll',
      'oauth_cancel',
    }.contains(body['command']);
    if ((const {
              'set_api_key',
              'set_default',
              'remove',
            }.contains(body['command']) ||
            oauth) &&
        (const {'ok', 'applied_restart_failed'}.contains(result['state']) ||
            oauth &&
                result['state'] == 'failed' &&
                result['code'] == 'credentials_applied_restart_failed')) {
      // OAuth uses failed/code for an applied restart warning; cancellation
      // can also return a completed sign-in. Refresh before admission retires.
      onMutationApplied?.call();
    }
    _admit();
    if (result['state'] == 'applied_restart_failed') {
      throw AgentCredentialsException.remote(
        'credentials_applied_restart_failed',
      ).atCommand(body['command']);
    }
    return result;
  }

  Future<Map<String, dynamic>> _request(
    Map<String, dynamic> body, {
    String? requestId,
  }) async {
    try {
      await _requireAdministrator();
      return await runZoned(
        () => request(body, requestId: requestId),
        zoneValues: {
          _credentialsCommandZone: agentCredentialsCommand(body['command']),
        },
      );
    } on AgentCredentialsException catch (error) {
      throw error.atCommand(body['command']);
    }
  }

  Future<void> _requireAdministrator() async {
    _admit();
    if (isAdministrator != null && !await isAdministrator!()) {
      throw const AgentCredentialsException(
        AgentCredentialsFailure.unauthorizedDevice,
      );
    }
    _admit();
  }

  void _validateReply(Map<String, dynamic> result, String stage) {
    try {
      validateAgentCredentialsResult(result);
    } on Object catch (error) {
      diagnostic(
        LogEvents.apiAgentCredentialsFailed,
        fields: {
          'stage': LogValue.token(stage),
          'decodeStage': LogValue.token('shape'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.providerInvalidRequest),
        },
      );
      rethrow;
    }
  }

  Future<T> _run<T>(
    AgentCredentialOperation operation,
    Future<T> Function() action, {
    Duration? within,
  }) async {
    final watch = Stopwatch()..start();
    Object? reportedFailure;
    diagnostic(
      LogEvents.apiAgentCredentialsStarted,
      fields: {'operation': LogValue.name(operation)},
    );
    try {
      final result = await (within == null
          ? action()
          : bounded(
              action(),
              within: within,
              onTimeout: LogEvents.apiAgentCredentialsTimedOut,
              reportError: (error, elapsed) {
                reportedFailure = _reportFailure(operation, error, elapsed);
              },
            ));
      final failure = result is AgentOAuthResult
          ? result.failure
          : result is AgentModelVerification
          ? switch (result.state) {
              AgentVerificationState.verified => null,
              AgentVerificationState.unknown =>
                AgentCredentialsFailure.outcomeUnknown,
              AgentVerificationState.authFailed =>
                AgentCredentialsFailure.keyRejected,
              _ => AgentCredentialsFailure.remoteFailed,
            }
          : null;
      final failed = failure != null;
      diagnostic(
        failed
            ? agentCredentialsFailureEvent(AgentCredentialsException(failure))
            : LogEvents.apiAgentCredentialsOk,
        fields: {
          'operation': LogValue.name(operation),
          'durationMs': LogValue.elapsed(watch.elapsed),
          if (result is AgentOAuthResult) 'state': LogValue.name(result.state),
          if (result is AgentModelVerification)
            'state': LogValue.name(result.state),
          if (failed) ...{
            'reason': LogValue.name(failure),
            if (result is AgentOAuthResult && result.connectorCode != null)
              'connectorCode': LogValue.token(result.connectorCode!),
            'command': LogValue.token(
              operation == AgentCredentialOperation.verify
                  ? 'verify'
                  : operation == AgentCredentialOperation.oauthCancel
                  ? 'oauth_cancel'
                  : 'oauth_poll',
            ),
            'errorRuntimeType': LogValue.errorType(
              AgentCredentialsException(failure),
            ),
            'errorCode': LogValue.errorCode(
              AgentCredentialsException(failure).errorCode,
            ),
          },
        },
      );
      return result;
    } catch (error) {
      throw reportedFailure ?? _reportFailure(operation, error, watch.elapsed);
    }
  }

  Object _reportFailure(
    AgentCredentialOperation operation,
    Object error,
    Duration elapsed,
  ) {
    if (error is HermesRuntimeNotReadyException) {
      final unavailable = error;
      diagnostic(
        unavailable.cause is TimeoutException
            ? LogEvents.apiAgentCredentialsTimedOut
            : LogEvents.apiAgentCredentialsFailed,
        fields: {
          'operation': LogValue.name(operation),
          'durationMs': LogValue.elapsed(elapsed),
          'reason': LogValue.token('runtime_not_ready'),
          'errorCode': LogValue.errorCode(unavailable.errorCode),
          ...unavailable.fields,
        },
      );
      return unavailable;
    }
    final safe = error is AgentCredentialsException
        ? error
        : AgentCredentialsException(
            error is TimeoutException
                ? AgentCredentialsFailure.timedOut
                : error is SocketException ||
                      error is WebSocketException ||
                      error is HttpException ||
                      error is FormatException &&
                          error.message == 'mailbox_unavailable'
                ? AgentCredentialsFailure.unreachable
                : AgentCredentialsFailure.remoteFailed,
          );
    diagnostic(
      agentCredentialsFailureEvent(safe),
      fields: {
        'operation': LogValue.name(operation),
        'durationMs': LogValue.elapsed(elapsed),
        'reason': LogValue.name(safe.failure),
        if (safe.connectorCode != null)
          'connectorCode': LogValue.token(safe.connectorCode!),
        if (safe.command != null) 'command': LogValue.token(safe.command!),
        if (error is FormatException)
          'decodeStage': LogValue.token(
            error is E2eDecodeException ? error.stage : 'runtime_admission',
          ),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(safe.errorCode),
        ...connectorRefusalFields(error),
      },
    );
    return safe;
  }

  Future<AgentCredentialsStatus> status({String? actionId}) => _run(
    AgentCredentialOperation.status,
    () async => AgentCredentialsStatus.fromJson(
      await _send({'command': 'status', 'action_id': ?actionId}),
    ),
  );
  Future<AgentModelVerification> verify({required String requestId}) => _run(
    AgentCredentialOperation.verify,
    () async => AgentModelVerification.fromJson(
      await _send({'command': 'verify'}, requestId: requestId),
    ),
  );
  Future<List<AgentCredentialProvider>> providers() =>
      _run(AgentCredentialOperation.providers, () async {
        final result = await _send({'command': 'providers'});
        return List.unmodifiable(
          (result['providers'] as List).map(
            (v) => AgentCredentialProvider.fromJson(
              Map<String, dynamic>.from(v as Map),
            ),
          ),
        );
      });

  /// Caller keeps [requestId] when retrying an uncertain mutation.
  Future<void> setApiKey({
    required String provider,
    required String key,
    required bool consent,
    bool makeDefault = false,
    required String requestId,
  }) => _run(AgentCredentialOperation.setApiKey, () async {
    _admit();
    if (!consent) {
      throw const AgentCredentialsException(
        AgentCredentialsFailure.consentRequired,
      );
    }
    await _send({
      'command': 'set_api_key',
      'provider': provider,
      'key': key,
      'makeDefault': makeDefault,
    }, requestId: requestId);
  });

  /// Resolve once inside the handoff, before constructing immutable retries.
  Future<String> readExistingOpenRouterKey({required bool consent}) => _run(
    AgentCredentialOperation.savedKeyRead,
    () => _readConsentedOpenRouterKey(consent),
  );

  Future<String> _readConsentedOpenRouterKey(bool consent) async {
    _admit();
    if (!consent) {
      throw const AgentCredentialsException(
        AgentCredentialsFailure.consentRequired,
      );
    }
    await _requireAdministrator();
    final key = await readOpenRouterKey();
    _admit();
    if (key == null || key.isEmpty) {
      throw const AgentCredentialsException(AgentCredentialsFailure.keyMissing);
    }
    return key;
  }

  /// Consent is checked before touching the existing secure key store.
  Future<void> useExistingOpenRouterKey({
    required bool consent,
    bool makeDefault = true,
    required String requestId,
  }) => _run(AgentCredentialOperation.reuseOpenRouter, () async {
    final key = await _readConsentedOpenRouterKey(consent);
    await _send({
      'command': 'set_api_key',
      'provider': 'openrouter',
      'key': key,
      'makeDefault': makeDefault,
    }, requestId: requestId);
  });

  Future<AgentOAuthStart> startOAuth(
    String provider, {
    required String requestId,
  }) => _run(
    AgentCredentialOperation.oauthStart,
    () async => AgentOAuthStart.fromJson(
      await _send({
        'command': 'oauth_start',
        'provider': provider,
      }, requestId: requestId),
    ),
  );
  Future<AgentOAuthResult> pollOAuth(String session) => _run(
    AgentCredentialOperation.oauthPoll,
    () async => AgentOAuthResult.fromJson(
      await _send({'command': 'oauth_poll', 'session': session}),
    ),
  );
  Future<AgentOAuthResult> cancelOAuth(
    String session, {
    required String requestId,
  }) => _run(
    AgentCredentialOperation.oauthCancel,
    () async => AgentOAuthResult.fromJson(
      await _send({
        'command': 'oauth_cancel',
        'session': session,
      }, requestId: requestId),
    ),
  );
  Future<void> remove(String provider, {required String requestId}) =>
      _run(AgentCredentialOperation.remove, () async {
        await _send({
          'command': 'remove',
          'provider': provider,
        }, requestId: requestId);
      });
  Future<void> setDefault(
    String provider, {
    String? model,
    required String requestId,
  }) => _run(AgentCredentialOperation.setDefault, () async {
    final body = <String, dynamic>{
      'command': 'set_default',
      'provider': provider,
    };
    if (model != null) {
      body['model'] = model;
    }
    await _send(body, requestId: requestId);
  });
}

/// Safe log names are enums, never caller-supplied provider/model/session text.
enum AgentCredentialOperation {
  received,
  verify,
  readiness,
  status,
  providers,
  setApiKey,
  reuseOpenRouter,
  savedKeyRead,
  oauthStart,
  oauthPoll,
  oauthCancel,
  remove,
  setDefault,
}

void _record(LogEvent event, {required Map<String, LogValue> fields}) =>
    AppLogger.instance.event(event, fields: fields);

/// Uncertainty alone is not proof that a deadline expired.
LogEvent agentCredentialsFailureEvent(Object? error) => switch (error) {
  TimeoutException() => LogEvents.apiAgentCredentialsTimedOut,
  AgentCredentialsException(:final failure) => switch (failure) {
    AgentCredentialsFailure.timedOut => LogEvents.apiAgentCredentialsTimedOut,
    AgentCredentialsFailure.unauthorizedDevice =>
      LogEvents.apiAgentCredentialsBlocked,
    AgentCredentialsFailure.cancelled => LogEvents.apiAgentCredentialsCancelled,
    AgentCredentialsFailure.unreachable ||
    AgentCredentialsFailure.outcomeUnknown ||
    AgentCredentialsFailure.restartFailed ||
    AgentCredentialsFailure.appliedRestartFailed =>
      LogEvents.apiAgentCredentialsDegraded,
    _ => LogEvents.apiAgentCredentialsFailed,
  },
  _ => LogEvents.apiAgentCredentialsFailed,
};

/// Logs authenticated replies even when the caller exited before delivery.
/// Only fixed failure categories and counts leave this boundary.
void recordAgentCredentialsReply(
  Map<String, dynamic> body, {
  bool remoteError = false,
  AgentCredentialsDiagnostic? diagnostic,
}) {
  final verificationState = body['command'] == 'verify'
      ? AgentVerificationState.values
            .where((s) => s.wire == body['state'])
            .firstOrNull
      : null;
  final verificationFailure = switch (verificationState) {
    null || AgentVerificationState.verified => null,
    AgentVerificationState.unknown => const AgentCredentialsException(
      AgentCredentialsFailure.outcomeUnknown,
    ),
    AgentVerificationState.authFailed => const AgentCredentialsException(
      AgentCredentialsFailure.keyRejected,
    ),
    _ => const AgentCredentialsException(AgentCredentialsFailure.remoteFailed),
  };
  final failure =
      verificationFailure ??
      (body['state'] == 'applied_restart_failed'
          ? AgentCredentialsException.remote(
              'credentials_applied_restart_failed',
            )
          : remoteError || body['state'] == 'failed'
          ? AgentCredentialsException.remote(body['code'])
          : null);
  final state = AgentOAuthState.values
      .where((s) => s.name == body['state'])
      .firstOrNull;
  (diagnostic ?? _record)(
    failure == null
        ? LogEvents.apiAgentCredentialsOk
        : agentCredentialsFailureEvent(failure),
    fields: {
      'operation': LogValue.name(AgentCredentialOperation.received),
      'command': LogValue.token(
        agentCredentialsCommand(
          body['command'] ?? Zone.current[_credentialsCommandZone],
        ),
      ),
      if (state != null) 'state': LogValue.name(state),
      if (verificationState != null) 'state': LogValue.name(verificationState),
      'count': LogValue.count(
        body['providers'] is List ? (body['providers'] as List).length : 0,
      ),
      if (failure != null) ...{
        'reason': LogValue.name(failure.failure),
        if (failure.connectorCode != null)
          'connectorCode': LogValue.token(failure.connectorCode!),
        'errorRuntimeType': LogValue.errorType(failure),
        'errorCode': LogValue.errorCode(failure.errorCode),
      },
    },
  );
}
