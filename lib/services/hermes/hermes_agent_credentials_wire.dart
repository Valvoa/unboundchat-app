// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import '../e2e/protocol/protocol.dart';

/// Fixed local categories; remote error text is never retained or logged.
enum AgentCredentialsFailure {
  consentRequired,
  keyMissing,
  modelRequired,
  encryptedConnectorRequired,
  forbidden,
  unsupported,
  returnCodeRequired,
  externalLoginRequired,
  peersUpgradeRequired,
  rateLimited,
  busy,
  sessionUnavailable,
  cancelled,
  expired,
  outcomeUnknown,
  timedOut,
  appliedRestartFailed,
  invalidShape,
  remoteFailed,

  keyRejected,
  unreachable,
  oauthExpired,
  oauthFailed,
  restartFailed,
  unsupportedProvider,
  unauthorizedDevice,
}

/// Carries a stable app error category and a typed, content-free reason.
final class AgentCredentialsException with LoggableError implements Exception {
  const AgentCredentialsException(this.failure)
    : connectorCode = null,
      command = null;
  const AgentCredentialsException._(
    this.failure,
    this.connectorCode,
    this.command,
  );

  /// Only fixed wire codes and commands may survive into exported diagnostics.
  final String? connectorCode;

  /// The allowlisted command, when the caller can correlate its request.
  final String? command;

  /// Keeps the remote code while attaching a sanitized request command.
  AgentCredentialsException atCommand(Object? value) =>
      AgentCredentialsException._(
        failure,
        connectorCode,
        agentCredentialsCommand(value),
      );

  @override
  Map<String, LogValue> get fields => {
    'reason': LogValue.name(failure),
    if (connectorCode != null) 'connectorCode': LogValue.token(connectorCode!),
    if (command != null) 'command': LogValue.token(command!),
  };
  final AgentCredentialsFailure failure;
  @override
  String get errorCode => switch (failure) {
    AgentCredentialsFailure.unreachable =>
      AppErrorCode.agentCredentialsUnreachable,
    AgentCredentialsFailure.timedOut => AppErrorCode.providerTimeout,
    AgentCredentialsFailure.outcomeUnknown =>
      AppErrorCode.agentCredentialsOutcomeUnknown,
    AgentCredentialsFailure.cancelled => AppErrorCode.providerCancelled,
    AgentCredentialsFailure.restartFailed ||
    AgentCredentialsFailure.appliedRestartFailed =>
      AppErrorCode.agentCredentialsRestartFailed,
    AgentCredentialsFailure.unauthorizedDevice =>
      AppErrorCode.agentCredentialsUnauthorizedDevice,
    AgentCredentialsFailure.remoteFailed =>
      AppErrorCode.agentCredentialsRemoteFailed,
    _ => AppErrorCode.providerAuthenticationFailed,
  };
  @override
  String toString() => 'AgentCredentialsException(${failure.name})';
  factory AgentCredentialsException.remote(Object? code) =>
      AgentCredentialsException._(
        switch (code) {
          'credentials_model_required' => AgentCredentialsFailure.modelRequired,
          'credentials_key_rejected' => AgentCredentialsFailure.keyRejected,
          'credentials_unreachable' => AgentCredentialsFailure.unreachable,
          'credentials_oauth_expired' ||
          'credentials_expired' => AgentCredentialsFailure.oauthExpired,
          'credentials_oauth_failed' => AgentCredentialsFailure.oauthFailed,
          'credentials_unauthorized_device' ||
          'credentials_forbidden' ||
          'forbidden' => AgentCredentialsFailure.unauthorizedDevice,
          'credentials_unsupported_provider' ||
          'credentials_provider_unsupported' ||
          'unsupported_operation' =>
            AgentCredentialsFailure.unsupportedProvider,
          'credentials_return_code_required' =>
            AgentCredentialsFailure.returnCodeRequired,
          'credentials_external_login_required' =>
            AgentCredentialsFailure.externalLoginRequired,
          'credentials_peers_upgrade_required' =>
            AgentCredentialsFailure.peersUpgradeRequired,
          'credentials_rate_limited' => AgentCredentialsFailure.rateLimited,
          'credentials_busy' => AgentCredentialsFailure.busy,
          'credentials_session_unavailable' || 'credentials_session_lost' =>
            AgentCredentialsFailure.sessionUnavailable,
          'credentials_cancelled' => AgentCredentialsFailure.cancelled,
          'credentials_outcome_unknown' || 'credentials_idempotency_conflict' =>
            AgentCredentialsFailure.outcomeUnknown,
          'credentials_timed_out' => AgentCredentialsFailure.timedOut,
          'credentials_applied_restart_failed' =>
            AgentCredentialsFailure.restartFailed,
          'credentials_invalid_shape' => AgentCredentialsFailure.invalidShape,
          _ => AgentCredentialsFailure.remoteFailed,
        },
        agentCredentialsRemoteCode(code),
        null,
      );
}

/// Remote text is untrusted even after the envelope signature passes.
String agentCredentialsRemoteCode(Object? value) => switch (value) {
  String code
      when const {
        'credentials_model_required',
        'credentials_key_rejected',
        'credentials_unreachable',
        'credentials_oauth_expired',
        'credentials_expired',
        'credentials_oauth_failed',
        'credentials_unauthorized_device',
        'credentials_forbidden',
        'forbidden',
        'credentials_unsupported_provider',
        'credentials_provider_unsupported',
        'unsupported_operation',
        'credentials_return_code_required',
        'credentials_external_login_required',
        'credentials_peers_upgrade_required',
        'credentials_rate_limited',
        'credentials_busy',
        'credentials_session_unavailable',
        'credentials_session_lost',
        'credentials_cancelled',
        'credentials_outcome_unknown',
        'credentials_idempotency_conflict',
        'credentials_timed_out',
        'credentials_applied_restart_failed',
        'credentials_invalid_shape',
        'credentials_hermes_failed',
        'credentials_hermes_unavailable',
        'credentials_python_unavailable',
        'credentials_runtime_unavailable',
        'credentials_runtime_invalid',
        'credentials_output_limit',
        'credentials_validation_failed',
        'credentials_restart_scope_unavailable',
        'credentials_restart_path_changed',
        'credentials_restart_not_prepared',
        'credentials_receipt_limit',
      }.contains(code) =>
    code,
  _ => AppErrorCode.agentCredentialsRemoteUnclassified,
};

/// Arbitrary peer text never becomes a diagnostic command name.
String agentCredentialsCommand(Object? value) =>
    value is String && agentCredentialsCommands.contains(value)
    ? value
    : 'unknown';

/// The app and reference TS validate the same exact shapes.
const agentCredentialsCommands = {
  'status',
  'verify',
  'providers',
  'set_api_key',
  'oauth_start',
  'oauth_poll',
  'oauth_cancel',
  'remove',
  'set_default',
};
Never _invalid() =>
    throw const AgentCredentialsException(AgentCredentialsFailure.invalidShape);
bool _provider(dynamic v) =>
    v is String && RegExp(r'^[a-z][a-z0-9-]{0,63}$').hasMatch(v);
bool _text(dynamic v, int cap) =>
    v is String &&
    v.isNotEmpty &&
    v.length <= cap &&
    !RegExp(r'[\x00-\x1f\x7f]').hasMatch(v);
bool _model(dynamic v) =>
    _text(v, 200) && !RegExp(r'\$|%[^%]*%').hasMatch(v as String);
void _exact(dynamic v, List<String> keys) {
  if (v is! Map || v.length != keys.length || !keys.every(v.containsKey)) {
    _invalid();
  }
}

void validateAgentCredentialsRequest(Map<String, dynamic> v) {
  final command = v['command'];
  if (!agentCredentialsCommands.contains(command)) {
    _invalid();
  }
  _exact(v, switch (command) {
    'providers' || 'verify' => ['command'],
    'status' => ['command', if (v.containsKey('action_id')) 'action_id'],
    'set_api_key' => ['command', 'provider', 'key', 'makeDefault'],
    'oauth_start' || 'remove' => ['command', 'provider'],
    'oauth_poll' || 'oauth_cancel' => ['command', 'session'],
    _ => ['command', 'provider', if (v.containsKey('model')) 'model'],
  });
  if (v.containsKey('action_id') &&
      (v['action_id'] is! String ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(v['action_id']))) {
    _invalid();
  }
  if (v.containsKey('provider') && !_provider(v['provider'])) {
    _invalid();
  }
  if (v.containsKey('session') &&
      (v['session'] is! String ||
          !RegExp(r'^[a-f0-9]{32}$').hasMatch(v['session']))) {
    _invalid();
  }
  if (command == 'set_api_key' &&
      (!_text(v['key'], 8192) ||
          v['key'].trim() != v['key'] ||
          v['makeDefault'] is! bool)) {
    _invalid();
  }
  if (v.containsKey('model') &&
      (!_model(v['model']) || v['model'].trim() != v['model'])) {
    _invalid();
  }
}

void validateAgentCredentialsResult(Map<String, dynamic> v) {
  final command = v['command'];
  if (!agentCredentialsCommands.contains(command) ||
      canonical(v).length > 49152) {
    _invalid();
  }
  if (v.containsKey('credential_revision') &&
      (v['credential_revision'] is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(v['credential_revision']))) {
    _invalid();
  }
  if (command == 'providers') {
    _exact(v, ['command', 'providers']);
    final rows = v['providers'];
    if (rows is! List || rows.length > 128) {
      _invalid();
    }
    final ids = <String>{};
    for (final p in rows) {
      _exact(p, [
        'provider',
        'auth_types',
        'remote_oauth',
        'oauth_unavailable_code',
      ]);
      final types = p['auth_types'];
      if (!_provider(p['provider']) ||
          !ids.add(p['provider']) ||
          types is! List ||
          types.length > 2 ||
          types.toSet().length != types.length ||
          !types.every((a) => a == 'api_key' || a == 'oauth') ||
          p['remote_oauth'] is! bool ||
          p['remote_oauth'] && !types.contains('oauth') ||
          !(p['oauth_unavailable_code'] == null ||
              {
                'credentials_return_code_required',
                'credentials_external_login_required',
              }.contains(p['oauth_unavailable_code']))) {
        _invalid();
      }
    }
  } else if (command == 'status') {
    _exact(v, [
      'command',
      'providers',
      'default_provider',
      'default_model',
      if (v.containsKey('action')) 'action',
      if (v.containsKey('credential_revision')) 'credential_revision',
    ]);
    if (v.containsKey('action')) {
      final action = v['action'];
      _exact(action, ['state', 'result', 'code']);
      if (!{'not_found', 'unknown', 'done'}.contains(action['state'])) {
        _invalid();
      }
      if (action['state'] != 'done') {
        if (action['result'] != null || action['code'] != null) _invalid();
      } else if (action['code'] != null) {
        if (action['result'] != null ||
            action['code'] is! String ||
            !RegExp(r'^credentials_[a-z_]{1,48}$').hasMatch(action['code'])) {
          _invalid();
        }
      } else {
        if (action['result'] is! Map<String, dynamic> ||
            {
              'status',
              'providers',
              'oauth_poll',
            }.contains(action['result']['command'])) {
          _invalid();
        }
        validateAgentCredentialsResult(
          action['result'] as Map<String, dynamic>,
        );
      }
    }
    final providers = v['providers'];
    if (providers is! List ||
        providers.length > 128 ||
        !(v['default_provider'] == null || _provider(v['default_provider'])) ||
        !(v['default_model'] == null || _model(v['default_model']))) {
      _invalid();
    }
    final ids = <String>{};
    for (final p in providers) {
      _exact(p, ['provider', 'auth']);
      if (!_provider(p['provider']) ||
          !ids.add(p['provider']) ||
          !{'api_key', 'oauth'}.contains(p['auth'])) {
        _invalid();
      }
    }
  } else if (command == 'verify') {
    _exact(v, [
      'command',
      'state',
      'provider',
      'model',
      if (v.containsKey('credential_revision')) 'credential_revision',
    ]);
    if (!AgentVerificationState.values.any((s) => s.wire == v['state']) ||
        !_provider(v['provider']) ||
        !_model(v['model']) ||
        (v['model'] as String).trim() != v['model']) {
      _invalid();
    }
  } else if (command == 'oauth_start') {
    _exact(v, [
      'command',
      'session',
      'verification_uri',
      'user_code',
      'expires_at',
    ]);
    if (v['session'] is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(v['session']) ||
        !_text(v['verification_uri'], 2048) ||
        !_text(v['user_code'], 128) ||
        v['expires_at'] is! int ||
        v['expires_at'] < 0 ||
        v['expires_at'] > 9007199254740991) {
      _invalid();
    }
    final url = Uri.tryParse(v['verification_uri']);
    if (url == null ||
        url.scheme != 'https' ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty) {
      _invalid();
    }
  } else if (command == 'oauth_poll' || command == 'oauth_cancel') {
    _exact(v, ['command', 'session', 'state', 'code']);
    if (v['session'] is! String ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(v['session']) ||
        !{'pending', 'ok', 'failed', 'cancelled'}.contains(v['state']) ||
        !(v['code'] == null ||
            v['code'] is String &&
                RegExp(r'^credentials_[a-z_]{1,48}$').hasMatch(v['code'])) ||
        (v['state'] == 'failed') != (v['code'] != null) ||
        command == 'oauth_poll' && v['state'] == 'cancelled' ||
        command == 'oauth_cancel' && v['state'] == 'pending') {
      _invalid();
    }
  } else {
    _exact(v, ['command', 'state']);
    if (!{'ok', 'applied_restart_failed'}.contains(v['state'])) {
      _invalid();
    }
  }
}

/// Secret-free discovery and current defaults.
final class AgentCredentialsStatus {
  AgentCredentialsStatus.fromJson(Map<String, dynamic> value)
    : providers = List.unmodifiable(
        (value['providers'] as List).map(
          (p) => AgentConfiguredProvider.fromJson(
            Map<String, dynamic>.from(p as Map),
          ),
        ),
      ),
      defaultProvider = value['default_provider'] as String?,
      defaultModel = value['default_model'] as String?,
      action = value['action'] as Map<String, dynamic>?,
      credentialRevision = value['credential_revision'] as String?;
  final List<AgentConfiguredProvider> providers;
  final String? defaultProvider;
  final String? defaultModel;
  final Map<String, dynamic>? action;
  final String? credentialRevision;
}

enum AgentCredentialAuth { apiKey, oauth }

/// Presence and sign-in method only; never a credential or an account label.
final class AgentConfiguredProvider {
  AgentConfiguredProvider.fromJson(Map<String, dynamic> value)
    : provider = value['provider'] as String,
      auth = value['auth'] == 'oauth'
          ? AgentCredentialAuth.oauth
          : AgentCredentialAuth.apiKey;
  final String provider;
  final AgentCredentialAuth auth;
}

/// Categories shared with the TS reference; unreachable is generated locally.
void validateAgentCredentialsFailure(Map<String, dynamic> value) {
  _exact(value, ['code']);
  if (!{
    'credentials_key_rejected',
    'credentials_unreachable',
    'credentials_oauth_expired',
    'credentials_oauth_failed',
    'credentials_applied_restart_failed',
    'credentials_unsupported_provider',
    'credentials_unauthorized_device',
  }.contains(value['code'])) {
    _invalid();
  }
}

/// Stock capability and whether this remote protocol can complete its sign-in.
final class AgentCredentialProvider {
  AgentCredentialProvider.fromJson(Map<String, dynamic> value)
    : provider = value['provider'] as String,
      authTypes = List<String>.unmodifiable(value['auth_types'] as List),
      remoteOAuth = value['remote_oauth'] as bool,
      unavailable = value['oauth_unavailable_code'] == null
          ? null
          : AgentCredentialsException.remote(
              value['oauth_unavailable_code'],
            ).failure;
  final String provider;
  final List<String> authTypes;
  final bool remoteOAuth;
  final AgentCredentialsFailure? unavailable;
}

/// Private sign-in instructions. Never pass these fields to diagnostics.
final class AgentOAuthStart {
  AgentOAuthStart.fromJson(Map<String, dynamic> value)
    : session = value['session'] as String,
      verificationUri = Uri.parse(value['verification_uri'] as String),
      userCode = value['user_code'] as String,
      expiresAt = DateTime.fromMillisecondsSinceEpoch(
        value['expires_at'] as int,
      );
  final String session;
  final Uri verificationUri;
  final String userCode;
  final DateTime expiresAt;
}

enum AgentOAuthState { pending, ok, failed, cancelled }

/// Poll/cancel outcome; a timeout remains unknown.
final class AgentOAuthResult {
  AgentOAuthResult.fromJson(Map<String, dynamic> value)
    : state = AgentOAuthState.values.byName(value['state'] as String),
      connectorCode = value['code'] == null
          ? null
          : agentCredentialsRemoteCode(value['code']),
      failure = value['code'] == null
          ? null
          : AgentCredentialsException.remote(value['code']).failure;
  final AgentOAuthState state;
  final AgentCredentialsFailure? failure;

  /// A fixed remote code; OAuth URLs, codes and tokens never enter this field.
  final String? connectorCode;
}

/// No provider output or upstream prose crosses the verification boundary.
enum AgentVerificationState {
  verified('verified'),
  authFailed('auth_failed'),
  noCredit('no_credit'),
  modelUnavailable('model_unavailable'),
  rateLimited('rate_limited'),
  providerOutage('provider_outage'),
  unknown('unknown');

  const AgentVerificationState(this.wire);
  final String wire;
}

/// Bounded probe evidence for the exact configured provider and model.
final class AgentModelVerification {
  AgentModelVerification.fromJson(Map<String, dynamic> value)
    : state = AgentVerificationState.values.firstWhere(
        (s) => s.wire == value['state'],
      ),
      provider = value['provider'] as String,
      model = value['model'] as String,
      credentialRevision = value['credential_revision'] as String?;
  final AgentVerificationState state;
  final String provider;
  final String model;
  final String? credentialRevision;
}
