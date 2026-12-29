// SPDX-License-Identifier: MIT
/// Structured "Google auth missing" state for agent runs.
///
/// When a connector capability fails because no account is connected or a
/// scope class was never granted, the kernel emits safe result fields
/// ([connectorAuthFailureResultFields]) and the orchestrator records this
/// value under [agentConnectorAuthRecoveryMetadataKey] in run metadata so the
/// UI can offer a "Connect Google" shortcut. Unlike browser recovery there is
/// no pause/resume lifecycle: the capability failure stands and the card only
/// navigates to connector settings.
///
/// Recovery stores enum tokens, a sanitized capability name, a timestamp,
/// and optionally the opaque UUID of the local connector account row.
const agentConnectorAuthRecoveryMetadataKey = 'agentConnectorAuthRecovery';
const agentConnectorAuthRecoveryMetadataVersion = 1;

const agentConnectorProviderFamilyResultKey = 'provider_family';
const agentConnectorMissingScopeClassResultKey = 'missing_scope_class';

/// The runtime strips `agent_failure_` fields from model-visible tool output.
const agentConnectorAccountRefResultKey = 'agent_failure_connector_account_ref';
const _accountRefMetadataKey = 'account_ref';

enum AgentConnectorFamily {
  drive,
  gmail,
  calendar,
  contacts;

  String get jsonName => switch (this) {
    AgentConnectorFamily.drive => 'drive',
    AgentConnectorFamily.gmail => 'gmail',
    AgentConnectorFamily.calendar => 'calendar',
    AgentConnectorFamily.contacts => 'contacts',
  };

  static AgentConnectorFamily? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final family in values) {
      if (family.jsonName == text || family.name == text) return family;
    }
    return null;
  }
}

enum AgentConnectorAuthBlockedReason {
  notConnected,
  scopeMissing;

  String get jsonName => switch (this) {
    AgentConnectorAuthBlockedReason.notConnected => 'not_connected',
    AgentConnectorAuthBlockedReason.scopeMissing => 'scope_missing',
  };

  static AgentConnectorAuthBlockedReason? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final reason in values) {
      if (reason.jsonName == text || reason.name == text) return reason;
    }
    return null;
  }
}

enum AgentConnectorScopeClass {
  read,
  write;

  String get jsonName => switch (this) {
    AgentConnectorScopeClass.read => 'read',
    AgentConnectorScopeClass.write => 'write',
  };

  static AgentConnectorScopeClass? fromJson(Object? value) {
    final text = value?.toString().trim();
    for (final scopeClass in values) {
      if (scopeClass.jsonName == text || scopeClass.name == text) {
        return scopeClass;
      }
    }
    return null;
  }
}

class AgentConnectorAuthRecovery {
  AgentConnectorAuthRecovery({
    required AgentConnectorAuthBlockedReason reason,
    required AgentConnectorFamily family,
    required AgentConnectorScopeClass scopeClass,
    String? capabilityName,
    DateTime? createdAt,
    String? accountRef,
  }) : this._(
         reason: reason,
         family: family,
         scopeClass: scopeClass,
         capabilityName: capabilityName,
         createdAt: createdAt,
         accountRef: accountRef,
         hasAccountRef: accountRef != null,
       );

  AgentConnectorAuthRecovery._({
    required this.reason,
    required this.family,
    required this.scopeClass,
    required this.hasAccountRef,
    required Object? accountRef,
    String? capabilityName,
    DateTime? createdAt,
  }) : accountRef = _safeAccountRef(accountRef),
       capabilityName = _safeToken(capabilityName, maxChars: 120),
       createdAt = (createdAt ?? DateTime.now()).toUtc();

  final AgentConnectorAuthBlockedReason reason;
  final AgentConnectorFamily family;
  final AgentConnectorScopeClass scopeClass;
  final String? capabilityName;
  final DateTime createdAt;

  /// The persisted UUID of the failing connector account row, when valid.
  final String? accountRef;

  /// A malformed explicit reference remains unresolved instead of falling
  /// back to the primary account as an older record would.
  final bool hasAccountRef;

  Map<String, dynamic> toJson() {
    return {
      'version': agentConnectorAuthRecoveryMetadataVersion,
      'reason': reason.jsonName,
      'family': family.jsonName,
      'scope_class': scopeClass.jsonName,
      if (capabilityName != null) 'capability_name': capabilityName,
      if (hasAccountRef) _accountRefMetadataKey: accountRef,
      'created_at': createdAt.toUtc().toIso8601String(),
    };
  }

  static AgentConnectorAuthRecovery? fromRunMetadata(
    Map<String, dynamic>? metadata,
  ) {
    return tryFromJson(metadata?[agentConnectorAuthRecoveryMetadataKey]);
  }

  static AgentConnectorAuthRecovery? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    final version = _intValue(raw['version']);
    if (version != agentConnectorAuthRecoveryMetadataVersion) return null;
    final reason = AgentConnectorAuthBlockedReason.fromJson(raw['reason']);
    final family = AgentConnectorFamily.fromJson(raw['family']);
    final scopeClass = AgentConnectorScopeClass.fromJson(raw['scope_class']);
    final createdAt = _dateValue(raw['created_at']);
    if (reason == null ||
        family == null ||
        scopeClass == null ||
        createdAt == null) {
      return null;
    }
    return AgentConnectorAuthRecovery._(
      reason: reason,
      family: family,
      scopeClass: scopeClass,
      capabilityName: _safeToken(raw['capability_name'], maxChars: 120),
      accountRef: raw[_accountRefMetadataKey],
      hasAccountRef: raw.containsKey(_accountRefMetadataKey),
      createdAt: createdAt,
    );
  }

  /// Builds a recovery from a failed capability's result data, or null when
  /// the failure is not a connector-auth failure. Requires both a known
  /// auth `error_type` token and a parsable `provider_family`.
  static AgentConnectorAuthRecovery? fromCapabilityResult({
    required String capabilityName,
    required Map<String, dynamic> data,
    DateTime? now,
  }) {
    final reason = AgentConnectorAuthBlockedReason.fromJson(data['error_type']);
    final family = AgentConnectorFamily.fromJson(
      data[agentConnectorProviderFamilyResultKey],
    );
    if (reason == null || family == null) return null;
    final scopeClass =
        AgentConnectorScopeClass.fromJson(
          data[agentConnectorMissingScopeClassResultKey],
        ) ??
        AgentConnectorScopeClass.read;
    return AgentConnectorAuthRecovery._(
      reason: reason,
      family: family,
      scopeClass: scopeClass,
      capabilityName: capabilityName,
      accountRef: data[agentConnectorAccountRefResultKey],
      hasAccountRef: data.containsKey(agentConnectorAccountRefResultKey),
      createdAt: now,
    );
  }
}

/// Safe result-data fields a connector capability emits when it fails for a
/// missing account or missing scope class. [accountRef] is the failing
/// connector row's persisted account UUID.
Map<String, dynamic> connectorAuthFailureResultFields({
  required AgentConnectorAuthBlockedReason reason,
  required AgentConnectorFamily family,
  required AgentConnectorScopeClass scopeClass,
  String? accountRef,
}) {
  return {
    'error_type': reason.jsonName,
    agentConnectorProviderFamilyResultKey: family.jsonName,
    agentConnectorMissingScopeClassResultKey: scopeClass.jsonName,
    if (accountRef != null)
      agentConnectorAccountRefResultKey: _safeAccountRef(accountRef),
  };
}

final _accountUuidPattern = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);

String? _safeAccountRef(Object? raw) {
  if (raw is! String) return null;
  final value = _safeToken(raw, maxChars: 36);
  return value != null && _accountUuidPattern.hasMatch(value) ? value : null;
}

String? _safeToken(Object? raw, {required int maxChars}) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > maxChars) return null;
  if (!RegExp(r'^[A-Za-z0-9_.:-]+$').hasMatch(value)) return null;
  return value;
}

int? _intValue(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value);
  return null;
}

DateTime? _dateValue(Object? value) {
  final text = value?.toString();
  if (text == null || text.isEmpty) return null;
  return DateTime.tryParse(text)?.toUtc();
}
