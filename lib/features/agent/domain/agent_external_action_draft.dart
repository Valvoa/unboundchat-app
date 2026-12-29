// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

const agentExternalActionDraftsMetadataKey = 'agentExternalActionDrafts';

const agentExternalActionOperationBindingVersion = 1;

const agentEmailMatchWhoSubjectKey = 'emailMatchWhoSubject';
const agentEmailMatchWhoTextKey = 'emailMatchWhoText';
const agentEmailMatchSubjectTextKey = 'emailMatchSubjectText';
const agentRepeatsUnknownEmailSendKey = 'repeatsUnknownEmailSend';
const agentEmailSendProvenUnsentKey = 'emailSendProvenUnsent';

enum AgentExternalActionType {
  emailSend,
  emailProviderDraftCreate,
  calendarCreate,
  calendarUpdate,
  calendarDelete,
  driveUpload,
  driveShare,
  driveDelete,
  driveMove,
  projectFileTombstone,
  instructionFileWrite,
  browserFormFill,
  browserSubmit,
  paymentSubmit,
  bookingSubmit,
  publishShare,
}

enum AgentExternalActionRiskLevel { low, medium, high, critical }

enum AgentExternalActionDraftStatus {
  pending,
  confirmed,
  executing,
  rejected,
  expired,
  executed,

  /// The claimed provider call failed without a confirmed result. Terminal:
  /// the approval is used up and never runs the action again.
  outcomeUnknown,
}

enum AgentExternalActionDraftGuardStatus {
  allowed,
  missing,
  tokenMismatch,
  providerMismatch,
  actionTypeMismatch,
  operationBindingMissing,
  operationBindingMismatch,
  notConfirmed,
  rejected,
  expired,
  alreadyExecuted,
  alreadyExecuting,
  outcomeUnknown,
}

extension AgentExternalActionTypeJson on AgentExternalActionType {
  String get jsonName {
    return switch (this) {
      AgentExternalActionType.emailSend => 'email_send',
      AgentExternalActionType.emailProviderDraftCreate =>
        'email_provider_draft_create',
      AgentExternalActionType.calendarCreate => 'calendar_create',
      AgentExternalActionType.calendarUpdate => 'calendar_update',
      AgentExternalActionType.calendarDelete => 'calendar_delete',
      AgentExternalActionType.driveUpload => 'drive_upload',
      AgentExternalActionType.driveShare => 'drive_share',
      AgentExternalActionType.driveDelete => 'drive_delete',
      AgentExternalActionType.driveMove => 'drive_move',
      AgentExternalActionType.projectFileTombstone => 'project_file_tombstone',
      AgentExternalActionType.instructionFileWrite => 'instruction_file_write',
      AgentExternalActionType.browserFormFill => 'browser_form_fill',
      AgentExternalActionType.browserSubmit => 'browser_submit',
      AgentExternalActionType.paymentSubmit => 'payment_submit',
      AgentExternalActionType.bookingSubmit => 'booking_submit',
      AgentExternalActionType.publishShare => 'publish_share',
    };
  }
}

extension AgentExternalActionRiskLevelJson on AgentExternalActionRiskLevel {
  String get jsonName {
    return switch (this) {
      AgentExternalActionRiskLevel.low => 'low',
      AgentExternalActionRiskLevel.medium => 'medium',
      AgentExternalActionRiskLevel.high => 'high',
      AgentExternalActionRiskLevel.critical => 'critical',
    };
  }
}

extension AgentExternalActionDraftStatusJson on AgentExternalActionDraftStatus {
  String get jsonName {
    return switch (this) {
      AgentExternalActionDraftStatus.pending => 'pending',
      AgentExternalActionDraftStatus.confirmed => 'confirmed',
      AgentExternalActionDraftStatus.executing => 'executing',
      AgentExternalActionDraftStatus.rejected => 'rejected',
      AgentExternalActionDraftStatus.expired => 'expired',
      AgentExternalActionDraftStatus.executed => 'executed',
      AgentExternalActionDraftStatus.outcomeUnknown => 'outcome_unknown',
    };
  }
}

AgentExternalActionType? agentExternalActionTypeFromJson(String? value) {
  for (final type in AgentExternalActionType.values) {
    if (type.jsonName == value || type.name == value) return type;
  }
  return null;
}

AgentExternalActionRiskLevel? agentExternalActionRiskLevelFromJson(
  String? value,
) {
  for (final level in AgentExternalActionRiskLevel.values) {
    if (level.jsonName == value || level.name == value) return level;
  }
  return null;
}

AgentExternalActionDraftStatus? agentExternalActionDraftStatusFromJson(
  String? value,
) {
  for (final status in AgentExternalActionDraftStatus.values) {
    if (status.jsonName == value || status.name == value) return status;
  }
  return null;
}

class AgentExternalActionDraft {
  const AgentExternalActionDraft({
    required this.id,
    required this.confirmationToken,
    required this.provider,
    required this.actionType,
    required this.targetSummary,
    required this.riskLevel,
    required this.sanitizedPayloadSummary,
    required this.createdAt,
    required this.expiresAt,
    required this.status,
    this.context = const <String, dynamic>{},
    this.operationBindingHash,
    this.operationBindingVersion,
    this.decidedAt,
    this.executionStartedAt,
    this.executedAt,
  });

  factory AgentExternalActionDraft.create({
    required String id,
    required String confirmationToken,
    required String provider,
    required AgentExternalActionType actionType,
    required String targetSummary,
    required AgentExternalActionRiskLevel riskLevel,
    required String sanitizedPayloadSummary,
    required DateTime createdAt,
    required DateTime expiresAt,
    Map<String, dynamic> context = const <String, dynamic>{},
    String? operationBindingHash,
    int? operationBindingVersion,
  }) {
    return AgentExternalActionDraft(
      id: sanitizeAgentExternalActionIdentifier(id),
      confirmationToken: sanitizeAgentExternalActionIdentifier(
        confirmationToken,
      ),
      provider: sanitizeAgentExternalActionSummary(
        provider,
        maxChars: 80,
        fallback: 'External provider',
      ),
      actionType: actionType,
      targetSummary: sanitizeAgentExternalActionSummary(
        targetSummary,
        maxChars: 160,
        fallback: 'External target',
      ),
      riskLevel: riskLevel,
      sanitizedPayloadSummary: sanitizeAgentExternalActionSummary(
        sanitizedPayloadSummary,
        maxChars: 500,
        fallback: 'Sanitized action summary unavailable',
      ),
      createdAt: createdAt.toUtc(),
      expiresAt: expiresAt.toUtc(),
      status: AgentExternalActionDraftStatus.pending,
      context: sanitizeAgentExternalActionContext(context),
      operationBindingHash: sanitizeAgentExternalActionBindingHash(
        operationBindingHash,
      ),
      operationBindingVersion: operationBindingHash == null
          ? null
          : (operationBindingVersion ??
                agentExternalActionOperationBindingVersion),
    );
  }

  static const currentVersion = 3;

  final String id;
  final String confirmationToken;
  final String provider;
  final AgentExternalActionType actionType;
  final String targetSummary;
  final AgentExternalActionRiskLevel riskLevel;
  final String sanitizedPayloadSummary;
  final DateTime createdAt;
  final DateTime expiresAt;
  final AgentExternalActionDraftStatus status;
  final Map<String, dynamic> context;
  final String? operationBindingHash;
  final int? operationBindingVersion;
  final DateTime? decidedAt;
  final DateTime? executionStartedAt;
  final DateTime? executedAt;

  bool get isPending => status == AgentExternalActionDraftStatus.pending;

  bool get isConfirmed => status == AgentExternalActionDraftStatus.confirmed;

  bool get canExpire =>
      status == AgentExternalActionDraftStatus.pending ||
      status == AgentExternalActionDraftStatus.confirmed;

  /// Whether an earlier send of this email had no known result when this one
  /// was prepared, so a person has to decide about the repeat.
  bool get repeatsUnknownEmailSend =>
      actionType == AgentExternalActionType.emailSend &&
      context[agentRepeatsUnknownEmailSendKey] == true;

  /// Compares with the keys from `agentEmailMatchKeys`. A draft stored before
  /// those keys existed matches only as exactly the same operation.
  bool sendsSameEmail(Map<String, String> matchKeys, String bindingHash) {
    if (actionType != AgentExternalActionType.emailSend) return false;
    return matchKeys.keys.any(context.containsKey)
        ? matchKeys.entries.any((entry) => context[entry.key] == entry.value)
        : operationBindingHash == bindingHash;
  }

  bool isExpiredAt(DateTime now) {
    return !expiresAt.isAfter(now.toUtc());
  }

  bool isActiveAt(DateTime now) {
    return isPending && !isExpiredAt(now);
  }

  bool isExecutableAt(DateTime now) {
    return isConfirmed && !isExpiredAt(now);
  }

  AgentExternalActionDraft effectiveAt(DateTime now) {
    if (canExpire && isExpiredAt(now)) {
      return copyWith(
        status: AgentExternalActionDraftStatus.expired,
        decidedAt: decidedAt ?? now.toUtc(),
      );
    }
    return this;
  }

  AgentExternalActionDraft copyWith({
    String? id,
    String? confirmationToken,
    String? provider,
    AgentExternalActionType? actionType,
    String? targetSummary,
    AgentExternalActionRiskLevel? riskLevel,
    String? sanitizedPayloadSummary,
    DateTime? createdAt,
    DateTime? expiresAt,
    AgentExternalActionDraftStatus? status,
    Map<String, dynamic>? context,
    String? operationBindingHash,
    int? operationBindingVersion,
    DateTime? decidedAt,
    DateTime? executionStartedAt,
    DateTime? executedAt,
  }) {
    return AgentExternalActionDraft(
      id: id ?? this.id,
      confirmationToken: confirmationToken ?? this.confirmationToken,
      provider: provider ?? this.provider,
      actionType: actionType ?? this.actionType,
      targetSummary: targetSummary ?? this.targetSummary,
      riskLevel: riskLevel ?? this.riskLevel,
      sanitizedPayloadSummary:
          sanitizedPayloadSummary ?? this.sanitizedPayloadSummary,
      createdAt: (createdAt ?? this.createdAt).toUtc(),
      expiresAt: (expiresAt ?? this.expiresAt).toUtc(),
      status: status ?? this.status,
      context: context == null
          ? this.context
          : sanitizeAgentExternalActionContext(context),
      operationBindingHash: operationBindingHash ?? this.operationBindingHash,
      operationBindingVersion:
          operationBindingVersion ?? this.operationBindingVersion,
      decidedAt: decidedAt?.toUtc() ?? this.decidedAt,
      executionStartedAt:
          executionStartedAt?.toUtc() ?? this.executionStartedAt,
      executedAt: executedAt?.toUtc() ?? this.executedAt,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'confirmationToken': confirmationToken,
      'provider': provider,
      'actionType': actionType.jsonName,
      'targetSummary': targetSummary,
      'riskLevel': riskLevel.jsonName,
      'sanitizedPayloadSummary': sanitizedPayloadSummary,
      'createdAt': createdAt.toUtc().toIso8601String(),
      'expiresAt': expiresAt.toUtc().toIso8601String(),
      'status': status.jsonName,
      if (context.isNotEmpty) 'context': context,
      if (operationBindingHash != null)
        'operationBindingHash': operationBindingHash,
      if (operationBindingVersion != null)
        'operationBindingVersion': operationBindingVersion,
      if (decidedAt != null) 'decidedAt': decidedAt!.toUtc().toIso8601String(),
      if (executionStartedAt != null)
        'executionStartedAt': executionStartedAt!.toUtc().toIso8601String(),
      if (executedAt != null)
        'executedAt': executedAt!.toUtc().toIso8601String(),
    };
  }

  static AgentExternalActionDraft? tryFromJson(Object? json) {
    if (json is! Map) return null;
    final id = sanitizeAgentExternalActionIdentifier(json['id']?.toString());
    final token = sanitizeAgentExternalActionIdentifier(
      json['confirmationToken']?.toString(),
    );
    final provider = sanitizeAgentExternalActionSummary(
      json['provider']?.toString(),
      maxChars: 80,
      fallback: 'External provider',
    );
    final actionType = agentExternalActionTypeFromJson(
      json['actionType']?.toString(),
    );
    final riskLevel = agentExternalActionRiskLevelFromJson(
      json['riskLevel']?.toString(),
    );
    final status = agentExternalActionDraftStatusFromJson(
      json['status']?.toString(),
    );
    final createdAt = DateTime.tryParse(json['createdAt']?.toString() ?? '');
    final expiresAt = DateTime.tryParse(json['expiresAt']?.toString() ?? '');
    if (id.isEmpty ||
        token.isEmpty ||
        actionType == null ||
        riskLevel == null ||
        status == null ||
        createdAt == null ||
        expiresAt == null) {
      return null;
    }
    return AgentExternalActionDraft(
      id: id,
      confirmationToken: token,
      provider: provider,
      actionType: actionType,
      targetSummary: sanitizeAgentExternalActionSummary(
        json['targetSummary']?.toString(),
        maxChars: 160,
        fallback: 'External target',
      ),
      riskLevel: riskLevel,
      sanitizedPayloadSummary: sanitizeAgentExternalActionSummary(
        json['sanitizedPayloadSummary']?.toString(),
        maxChars: 500,
        fallback: 'Sanitized action summary unavailable',
      ),
      createdAt: createdAt.toUtc(),
      expiresAt: expiresAt.toUtc(),
      status: status,
      context: sanitizeAgentExternalActionContext(json['context']),
      operationBindingHash: sanitizeAgentExternalActionBindingHash(
        json['operationBindingHash']?.toString(),
      ),
      operationBindingVersion: (json['operationBindingVersion'] as num?)
          ?.toInt(),
      decidedAt: DateTime.tryParse(
        json['decidedAt']?.toString() ?? '',
      )?.toUtc(),
      executionStartedAt: DateTime.tryParse(
        json['executionStartedAt']?.toString() ?? '',
      )?.toUtc(),
      executedAt: DateTime.tryParse(
        json['executedAt']?.toString() ?? '',
      )?.toUtc(),
    );
  }
}

class AgentExternalActionDraftState {
  const AgentExternalActionDraftState({
    this.version = AgentExternalActionDraft.currentVersion,
    this.drafts = const <AgentExternalActionDraft>[],
  });

  final int version;
  final List<AgentExternalActionDraft> drafts;

  static const empty = AgentExternalActionDraftState();

  factory AgentExternalActionDraftState.fromRunMetadata(
    Map<String, dynamic>? metadata,
  ) {
    final raw = metadata?[agentExternalActionDraftsMetadataKey];
    if (raw is! Map) return AgentExternalActionDraftState.empty;
    final drafts =
        (raw['drafts'] as List?)
            ?.map(AgentExternalActionDraft.tryFromJson)
            .nonNulls
            .toList(growable: false) ??
        const <AgentExternalActionDraft>[];
    return AgentExternalActionDraftState(
      version:
          (raw['version'] as num?)?.toInt() ??
          AgentExternalActionDraft.currentVersion,
      drafts: drafts,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'version': AgentExternalActionDraft.currentVersion,
      'drafts': drafts.map((draft) => draft.toJson()).toList(growable: false),
    };
  }

  AgentExternalActionDraft? draftById(String draftId) {
    final safeId = sanitizeAgentExternalActionIdentifier(draftId);
    for (final draft in drafts) {
      if (draft.id == safeId) return draft;
    }
    return null;
  }

  List<AgentExternalActionDraft> pendingDrafts({required DateTime now}) {
    return drafts
        .map((draft) => draft.effectiveAt(now))
        .where((draft) => draft.isActiveAt(now))
        .toList(growable: false);
  }

  List<AgentExternalActionDraft> visibleDrafts({required DateTime now}) {
    return drafts
        .map((draft) => draft.effectiveAt(now))
        .where(
          (draft) => draft.status != AgentExternalActionDraftStatus.executed,
        )
        .toList(growable: false);
  }

  AgentExternalActionDraftState upsert(AgentExternalActionDraft draft) {
    var replaced = false;
    final next = <AgentExternalActionDraft>[];
    for (final existing in drafts) {
      if (existing.id == draft.id) {
        next.add(draft);
        replaced = true;
      } else {
        next.add(existing);
      }
    }
    if (!replaced) next.add(draft);
    return AgentExternalActionDraftState(version: version, drafts: next);
  }

  AgentExternalActionDraftState expireStale(DateTime now) {
    return AgentExternalActionDraftState(
      version: version,
      drafts: drafts
          .map((draft) => draft.effectiveAt(now))
          .toList(growable: false),
    );
  }
}

class AgentExternalActionDraftGuardResult {
  const AgentExternalActionDraftGuardResult({required this.status, this.draft});

  final AgentExternalActionDraftGuardStatus status;
  final AgentExternalActionDraft? draft;

  bool get allowed => status == AgentExternalActionDraftGuardStatus.allowed;

  String get safeMessage {
    return switch (status) {
      AgentExternalActionDraftGuardStatus.allowed =>
        'External action confirmed.',
      AgentExternalActionDraftGuardStatus.missing =>
        'External action draft not found.',
      AgentExternalActionDraftGuardStatus.tokenMismatch =>
        'External action confirmation did not match.',
      AgentExternalActionDraftGuardStatus.providerMismatch =>
        'External action provider did not match.',
      AgentExternalActionDraftGuardStatus.actionTypeMismatch =>
        'External action type did not match.',
      AgentExternalActionDraftGuardStatus.operationBindingMissing =>
        'External action binding was missing.',
      AgentExternalActionDraftGuardStatus.operationBindingMismatch =>
        'External action binding did not match.',
      AgentExternalActionDraftGuardStatus.notConfirmed =>
        'External action is not confirmed.',
      AgentExternalActionDraftGuardStatus.rejected =>
        'External action was rejected.',
      AgentExternalActionDraftGuardStatus.expired =>
        'External action confirmation expired.',
      AgentExternalActionDraftGuardStatus.alreadyExecuted =>
        'External action was already executed.',
      AgentExternalActionDraftGuardStatus.alreadyExecuting =>
        'External action execution is already in progress.',
      AgentExternalActionDraftGuardStatus.outcomeUnknown =>
        'External action result is unknown. '
            'Check the provider before preparing it again.',
    };
  }

  static AgentExternalActionDraftGuardResult evaluate({
    required AgentExternalActionDraft? draft,
    required String confirmationToken,
    required String provider,
    required AgentExternalActionType actionType,
    required DateTime now,
    String? requiredOperationBindingHash,
  }) {
    final effective = draft?.effectiveAt(now);
    if (effective == null) {
      return const AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.missing,
      );
    }
    if (effective.confirmationToken !=
        sanitizeAgentExternalActionIdentifier(confirmationToken)) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.tokenMismatch,
        draft: effective,
      );
    }
    final safeProvider = sanitizeAgentExternalActionSummary(
      provider,
      maxChars: 80,
      fallback: 'External provider',
    );
    if (effective.provider != safeProvider) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.providerMismatch,
        draft: effective,
      );
    }
    if (effective.actionType != actionType) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.actionTypeMismatch,
        draft: effective,
      );
    }
    if (effective.status == AgentExternalActionDraftStatus.executing) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.alreadyExecuting,
        draft: effective,
      );
    }
    if (effective.status == AgentExternalActionDraftStatus.outcomeUnknown) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.outcomeUnknown,
        draft: effective,
      );
    }
    if (effective.status == AgentExternalActionDraftStatus.executed) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.alreadyExecuted,
        draft: effective,
      );
    }
    if (effective.status == AgentExternalActionDraftStatus.rejected) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.rejected,
        draft: effective,
      );
    }
    if (effective.status == AgentExternalActionDraftStatus.expired ||
        effective.isExpiredAt(now)) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.expired,
        draft: effective,
      );
    }
    if (!effective.isConfirmed) {
      return AgentExternalActionDraftGuardResult(
        status: AgentExternalActionDraftGuardStatus.notConfirmed,
        draft: effective,
      );
    }
    final requiredBinding = sanitizeAgentExternalActionBindingHash(
      requiredOperationBindingHash,
    );
    if (requiredBinding != null) {
      final draftBinding = sanitizeAgentExternalActionBindingHash(
        effective.operationBindingHash,
      );
      if (draftBinding == null) {
        return AgentExternalActionDraftGuardResult(
          status: AgentExternalActionDraftGuardStatus.operationBindingMissing,
          draft: effective,
        );
      }
      if (draftBinding != requiredBinding) {
        return AgentExternalActionDraftGuardResult(
          status: AgentExternalActionDraftGuardStatus.operationBindingMismatch,
          draft: effective,
        );
      }
    }
    return AgentExternalActionDraftGuardResult(
      status: AgentExternalActionDraftGuardStatus.allowed,
      draft: effective,
    );
  }
}

String agentExternalActionOperationBindingHash({
  required String provider,
  required AgentExternalActionType actionType,
  required Map<String, dynamic> payload,
}) {
  final canonical = jsonEncode(
    _canonicalOperationPayload({
      'provider': sanitizeAgentExternalActionSummary(
        provider,
        maxChars: 80,
        fallback: 'External provider',
      ),
      'actionType': actionType.jsonName,
      'payload': payload,
    }),
  );
  return sha256
      .convert(
        utf8.encode(
          'agent_external_action_binding_v'
          '$agentExternalActionOperationBindingVersion:$canonical',
        ),
      )
      .toString();
}

String sanitizeAgentExternalActionIdentifier(String? value) {
  final raw = value?.trim() ?? '';
  if (raw.isEmpty || raw.length > 120) return '';
  final buffer = StringBuffer();
  for (var i = 0; i < raw.length; i++) {
    final code = raw.codeUnitAt(i);
    final ok =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A) ||
        code == 0x2D ||
        code == 0x5F;
    if (!ok) return '';
    buffer.writeCharCode(code);
  }
  return buffer.toString();
}

String? sanitizeAgentExternalActionBindingHash(String? value) {
  final raw = value?.trim().toLowerCase();
  if (raw == null || raw.isEmpty) return null;
  if (raw.length != 64) return null;
  for (var i = 0; i < raw.length; i++) {
    final code = raw.codeUnitAt(i);
    final ok = (code >= 0x30 && code <= 0x39) || (code >= 0x61 && code <= 0x66);
    if (!ok) return null;
  }
  return raw;
}

Map<String, dynamic> sanitizeAgentExternalActionContext(Object? value) {
  if (value is! Map) return const <String, dynamic>{};
  final out = <String, dynamic>{};
  for (final entry in value.entries) {
    final key = entry.key.toString().trim();
    if (key.isEmpty || key.length > 64) continue;
    if (!RegExp(r'^[A-Za-z0-9_]+$').hasMatch(key)) continue;
    final rawValue = entry.value;
    if (rawValue is bool) {
      out[key] = rawValue;
    } else if (rawValue is int && rawValue >= 0 && rawValue <= (1 << 31)) {
      out[key] = rawValue;
    } else if (rawValue is String) {
      final safeValue = _sanitizeContextString(rawValue);
      if (safeValue != null) out[key] = safeValue;
    }
    if (out.length >= 24) break;
  }
  return Map.unmodifiable(out);
}

String? _sanitizeContextString(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || trimmed.length > 160) return null;
  if (RegExp(r'[\x00-\x20\x7F]').hasMatch(trimmed)) return null;
  if (trimmed.contains('@') ||
      trimmed.contains('/') ||
      trimmed.contains('\\') ||
      trimmed.contains('{') ||
      trimmed.contains('}') ||
      trimmed.contains(':')) {
    return null;
  }
  if (!RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch(trimmed)) return null;
  return trimmed;
}

String sanitizeAgentExternalActionSummary(
  String? value, {
  required int maxChars,
  required String fallback,
}) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return fallback;
  if (_looksLikeJson(raw) || _looksLikeHostPath(raw)) return fallback;
  final withoutUrls = raw.replaceAllMapped(
    RegExp(r'https?://[^\s<>"\)]+', caseSensitive: false),
    (match) => _sanitizedUrl(match.group(0)!) ?? '[redacted url]',
  );
  final withoutEmails = withoutUrls.replaceAll(
    RegExp(r'\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b', caseSensitive: false),
    '[redacted email]',
  );
  final withoutCredentialValues = withoutEmails.replaceAllMapped(
    RegExp(
      r'\b(api[-_ ]?key|token|secret|password|oauth|authorization)'
      r'\s*[:=]\s*[^\s,;]+',
      caseSensitive: false,
    ),
    (match) => '${match.group(1)}=[redacted]',
  );
  final normalized = withoutCredentialValues
      .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (normalized.isEmpty || _looksLikeHostPath(normalized)) return fallback;
  return normalized.length <= maxChars
      ? normalized
      : '${normalized.substring(0, maxChars - 3)}...';
}

String? _sanitizedUrl(String rawUrl) {
  final uri = Uri.tryParse(rawUrl);
  if (uri == null || uri.host.isEmpty) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (uri.userInfo.isNotEmpty) return null;
  return Uri(
    scheme: scheme,
    host: uri.host,
    port: _explicitPort(uri),
    path: uri.path,
  ).toString();
}

int? _explicitPort(Uri uri) {
  if (!uri.hasPort) return null;
  final defaultPort = uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  return uri.port == defaultPort ? null : uri.port;
}

bool _looksLikeJson(String value) {
  final trimmed = value.trimLeft();
  return trimmed.startsWith('{') || trimmed.startsWith('[');
}

bool _looksLikeHostPath(String value) {
  return RegExp(
    r'(^|[\s"\(])([A-Za-z]:\\|\\\\|/Users/|/home/|/var/|/tmp/)',
  ).hasMatch(value);
}

Object? _canonicalOperationPayload(Object? value) {
  if (value == null || value is num || value is bool || value is String) {
    return value;
  }
  if (value is DateTime) return value.toUtc().toIso8601String();
  if (value is Iterable) {
    return value.map(_canonicalOperationPayload).toList(growable: false);
  }
  if (value is Map) {
    final entries = <MapEntry<String, Object?>>[];
    for (final entry in value.entries) {
      entries.add(
        MapEntry(entry.key.toString(), _canonicalOperationPayload(entry.value)),
      );
    }
    entries.sort((a, b) => a.key.compareTo(b.key));
    return {for (final entry in entries) entry.key: entry.value};
  }
  return value.toString();
}
