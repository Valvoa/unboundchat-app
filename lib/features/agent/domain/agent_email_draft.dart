// SPDX-License-Identifier: MIT
import 'dart:convert';

const agentEmailDraftArtifactType = 'email_draft';
const agentEmailDraftJsonVersion = 1;
const agentEmailDraftMimeType = 'application/vnd.unboundchat.email-draft+json';

enum AgentEmailDraftStatus {
  editing,
  ready,
  providerDraftCreated,
  sent,
  archived;

  String get jsonName {
    return switch (this) {
      AgentEmailDraftStatus.editing => 'editing',
      AgentEmailDraftStatus.ready => 'ready',
      AgentEmailDraftStatus.providerDraftCreated => 'provider_draft_created',
      AgentEmailDraftStatus.sent => 'sent',
      AgentEmailDraftStatus.archived => 'archived',
    };
  }

  static AgentEmailDraftStatus fromJson(Object? value) {
    final raw = value?.toString().trim();
    for (final status in AgentEmailDraftStatus.values) {
      if (status.name == raw || status.jsonName == raw) return status;
    }
    return AgentEmailDraftStatus.editing;
  }
}

class AgentEmailDraftAttachmentMetadata {
  const AgentEmailDraftAttachmentMetadata({
    this.fileName,
    this.mimeType,
    this.sizeBytes,
  });

  factory AgentEmailDraftAttachmentMetadata.fromJson(Object? value) {
    if (value is! Map) return const AgentEmailDraftAttachmentMetadata();
    return AgentEmailDraftAttachmentMetadata(
      fileName: _rawOptionalText(value['fileName']),
      mimeType: _rawOptionalText(value['mimeType']),
      sizeBytes: _rawInt(value['sizeBytes']),
    );
  }

  factory AgentEmailDraftAttachmentMetadata.fromArguments(Object? value) {
    if (value is! Map) return const AgentEmailDraftAttachmentMetadata();
    return AgentEmailDraftAttachmentMetadata(
      fileName: _rawOptionalText(value['file_name'] ?? value['fileName']),
      mimeType: _rawOptionalText(value['mime_type'] ?? value['mimeType']),
      sizeBytes: _rawInt(value['size_bytes'] ?? value['sizeBytes']),
    );
  }

  final String? fileName;
  final String? mimeType;
  final int? sizeBytes;

  Map<String, dynamic> toJson() {
    return {
      if (fileName != null) 'fileName': fileName,
      if (mimeType != null) 'mimeType': mimeType,
      if (sizeBytes != null) 'sizeBytes': sizeBytes,
    };
  }

  List<String> validate() {
    final errors = <String>[];
    final name = fileName;
    if (name != null && !_isSafeText(name, maxChars: 160)) {
      errors.add('attachment_file_name');
    }
    final mime = mimeType;
    if (mime != null && _safeMimeType(mime) == null) {
      errors.add('attachment_mime_type');
    }
    final size = sizeBytes;
    if (size != null && (size < 0 || size > _maxAttachmentSizeBytes)) {
      errors.add('attachment_size');
    }
    return errors;
  }
}

class AgentEmailDraft {
  const AgentEmailDraft({
    this.to = const [],
    this.cc = const [],
    this.bcc = const [],
    this.subject = '',
    this.body = '',
    this.replyThreadId,
    this.sourceEventId,
    this.sourceThreadId,
    this.attachments = const [],
    this.providerAccountAlias,
    this.status = AgentEmailDraftStatus.editing,
  });

  factory AgentEmailDraft.fromJson(Object? value) {
    if (value is String) {
      return AgentEmailDraft.fromJson(jsonDecode(value));
    }
    if (value is! Map) {
      throw const FormatException('Email draft JSON must be an object.');
    }
    final version = (value['version'] as num?)?.toInt() ?? 0;
    if (version != agentEmailDraftJsonVersion) {
      throw const FormatException('Unsupported email draft JSON version.');
    }
    return AgentEmailDraft(
      to: parseRecipients(value['to']),
      cc: parseRecipients(value['cc']),
      bcc: parseRecipients(value['bcc']),
      subject: _rawText(value['subject']),
      body: _rawText(value['body']),
      replyThreadId: _rawOptionalText(value['replyThreadId']),
      sourceEventId: _rawOptionalText(
        value['sourceEventId'] ?? value['source_event_id'],
      ),
      sourceThreadId: _rawOptionalText(
        value['sourceThreadId'] ?? value['source_thread_id'],
      ),
      attachments: _attachmentsFromJson(value['attachments']),
      providerAccountAlias: _rawOptionalText(value['providerAccountAlias']),
      status: AgentEmailDraftStatus.fromJson(value['status']),
    );
  }

  factory AgentEmailDraft.fromArguments(Map<String, dynamic> arguments) {
    return AgentEmailDraft(
      to: parseRecipients(arguments['to']),
      cc: parseRecipients(arguments['cc']),
      bcc: parseRecipients(arguments['bcc']),
      subject: _rawText(arguments['subject']),
      body: _rawText(arguments['body']),
      replyThreadId: _rawOptionalText(arguments['reply_thread_id']),
      sourceEventId: _rawOptionalText(
        arguments['source_event_id'] ?? arguments['sourceEventId'],
      ),
      sourceThreadId: _rawOptionalText(
        arguments['source_thread_id'] ?? arguments['sourceThreadId'],
      ),
      attachments: _attachmentsFromArguments(arguments['attachments']),
      providerAccountAlias: _rawOptionalText(
        arguments['provider_account_alias'],
      ),
      status: AgentEmailDraftStatus.fromJson(arguments['status']),
    );
  }

  final List<String> to;
  final List<String> cc;
  final List<String> bcc;
  final String subject;
  final String body;
  final String? replyThreadId;
  final String? sourceEventId;
  final String? sourceThreadId;
  final List<AgentEmailDraftAttachmentMetadata> attachments;
  final String? providerAccountAlias;
  final AgentEmailDraftStatus status;

  int get recipientCount => to.length + cc.length + bcc.length;

  int get attachmentCount => attachments.length;

  bool get isReply => replyThreadId != null;

  bool get hasSourceContext => sourceEventId != null || sourceThreadId != null;

  AgentEmailDraft copyWith({
    List<String>? to,
    List<String>? cc,
    List<String>? bcc,
    String? subject,
    String? body,
    Object? replyThreadId = _sentinel,
    Object? sourceEventId = _sentinel,
    Object? sourceThreadId = _sentinel,
    List<AgentEmailDraftAttachmentMetadata>? attachments,
    Object? providerAccountAlias = _sentinel,
    AgentEmailDraftStatus? status,
  }) {
    return AgentEmailDraft(
      to: to ?? this.to,
      cc: cc ?? this.cc,
      bcc: bcc ?? this.bcc,
      subject: subject ?? this.subject,
      body: body ?? this.body,
      replyThreadId: identical(replyThreadId, _sentinel)
          ? this.replyThreadId
          : replyThreadId as String?,
      sourceEventId: identical(sourceEventId, _sentinel)
          ? this.sourceEventId
          : sourceEventId as String?,
      sourceThreadId: identical(sourceThreadId, _sentinel)
          ? this.sourceThreadId
          : sourceThreadId as String?,
      attachments: attachments ?? this.attachments,
      providerAccountAlias: identical(providerAccountAlias, _sentinel)
          ? this.providerAccountAlias
          : providerAccountAlias as String?,
      status: status ?? this.status,
    );
  }

  AgentEmailDraft normalizedForSave() {
    return AgentEmailDraft(
      to: List.unmodifiable(_dedupeRecipients(to)),
      cc: List.unmodifiable(_dedupeRecipients(cc)),
      bcc: List.unmodifiable(_dedupeRecipients(bcc)),
      subject: subject.length > _maxSubjectChars ? subject : subject.trim(),
      body: _normalizeDraftText(body, _maxBodyChars, trimRight: true),
      replyThreadId: _safeLocalThreadHandle(replyThreadId) ?? replyThreadId,
      sourceEventId: _safeLocalThreadHandle(sourceEventId) ?? sourceEventId,
      sourceThreadId: _safeLocalThreadHandle(sourceThreadId) ?? sourceThreadId,
      attachments: List.unmodifiable(
        attachments.map((attachment) {
          return AgentEmailDraftAttachmentMetadata(
            fileName: _rawOptionalText(attachment.fileName),
            mimeType: _safeMimeType(attachment.mimeType) ?? attachment.mimeType,
            sizeBytes: _safeSize(attachment.sizeBytes) ?? attachment.sizeBytes,
          );
        }),
      ),
      providerAccountAlias: _rawOptionalText(providerAccountAlias),
      status: status,
    );
  }

  AgentEmailDraftValidation validate() {
    final errors = <AgentEmailDraftValidationIssue>[];
    _validateRecipients(to, errors: errors);
    _validateRecipients(cc, errors: errors);
    _validateRecipients(bcc, errors: errors);

    if (recipientCount > _maxRecipientCount) {
      errors.add(AgentEmailDraftValidationIssue.tooManyRecipients);
    }
    if (requiresReadyFields && recipientCount == 0) {
      errors.add(AgentEmailDraftValidationIssue.missingRecipient);
    }
    if (!_isSafeText(subject, maxChars: _maxSubjectChars)) {
      errors.add(AgentEmailDraftValidationIssue.invalidSubject);
    }
    if (requiresReadyFields && subject.trim().isEmpty) {
      errors.add(AgentEmailDraftValidationIssue.missingSubject);
    }
    if (!_isSafeText(body, maxChars: _maxBodyChars, allowNewlines: true)) {
      errors.add(AgentEmailDraftValidationIssue.invalidBody);
    }
    if (requiresReadyFields && body.trim().isEmpty) {
      errors.add(AgentEmailDraftValidationIssue.missingBody);
    }
    if (replyThreadId != null &&
        _safeLocalThreadHandle(replyThreadId) == null) {
      errors.add(AgentEmailDraftValidationIssue.invalidReplyThread);
    }
    if ((sourceEventId != null &&
            _safeLocalThreadHandle(sourceEventId) == null) ||
        (sourceThreadId != null &&
            _safeLocalThreadHandle(sourceThreadId) == null)) {
      errors.add(AgentEmailDraftValidationIssue.invalidSourceReference);
    }
    if (providerAccountAlias != null &&
        !_isSafeText(providerAccountAlias!, maxChars: _maxAliasChars)) {
      errors.add(AgentEmailDraftValidationIssue.invalidProviderAccountAlias);
    }
    if (attachments.length > _maxAttachmentCount) {
      errors.add(AgentEmailDraftValidationIssue.tooManyAttachments);
    }
    for (final attachment in attachments) {
      if (attachment.validate().isNotEmpty) {
        errors.add(AgentEmailDraftValidationIssue.invalidAttachmentMetadata);
        break;
      }
    }
    return AgentEmailDraftValidation(List.unmodifiable(errors));
  }

  bool get requiresReadyFields {
    return status == AgentEmailDraftStatus.ready ||
        status == AgentEmailDraftStatus.providerDraftCreated ||
        status == AgentEmailDraftStatus.sent;
  }

  Map<String, dynamic> toJson() {
    final normalized = normalizedForSave();
    return {
      'version': agentEmailDraftJsonVersion,
      'kind': agentEmailDraftArtifactType,
      'to': normalized.to,
      'cc': normalized.cc,
      'bcc': normalized.bcc,
      'subject': normalized.subject,
      'body': normalized.body,
      if (normalized.replyThreadId != null)
        'replyThreadId': normalized.replyThreadId,
      if (normalized.sourceEventId != null)
        'sourceEventId': normalized.sourceEventId,
      if (normalized.sourceThreadId != null)
        'sourceThreadId': normalized.sourceThreadId,
      'attachments': normalized.attachments
          .map((attachment) => attachment.toJson())
          .toList(growable: false),
      if (normalized.providerAccountAlias != null)
        'providerAccountAlias': normalized.providerAccountAlias,
      'status': normalized.status.jsonName,
    };
  }

  String toJsonString() {
    return const JsonEncoder.withIndent('  ').convert(toJson());
  }

  Map<String, dynamic> safeMetadata() {
    final normalized = normalizedForSave();
    return {
      'artifactType': agentEmailDraftArtifactType,
      'format': 'json',
      'recipientCount': normalized.recipientCount,
      'attachmentCount': normalized.attachmentCount,
      'draftStatus': normalized.status.jsonName,
      'contentCharCount': normalized.body.length,
      'hasSourceContext': normalized.hasSourceContext,
    };
  }

  Map<String, dynamic> safeResultFields({
    required String fileId,
    required String fileName,
    required int sizeBytes,
  }) {
    final normalized = normalizedForSave();
    return {
      'file_id': fileId,
      'file_name': fileName,
      'kind': 'artifact',
      'mime_type': agentEmailDraftMimeType,
      'artifact_type': agentEmailDraftArtifactType,
      'recipient_count': normalized.recipientCount,
      'attachment_count': normalized.attachmentCount,
      'draft_status': normalized.status.jsonName,
      'has_source_context': normalized.hasSourceContext,
      'size_bytes': sizeBytes,
    };
  }

  static List<String> parseRecipients(Object? value) {
    if (value == null) return const [];
    if (value is String) return parseRecipientText(value);
    if (value is Iterable) {
      return value
          .expand((item) => parseRecipientText(item?.toString() ?? ''))
          .toList(growable: false);
    }
    return parseRecipientText(value.toString());
  }

  static List<String> parseRecipientText(String value) {
    if (value.trim().isEmpty) return const [];
    return value
        .split(RegExp(r'[,;]'))
        .map((part) => _normalizeEmailAddress(part))
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
  }

  static String recipientText(List<String> values) {
    return values.join(', ');
  }
}

enum AgentEmailDraftValidationIssue {
  missingRecipient,
  invalidRecipient,
  tooManyRecipients,
  missingSubject,
  invalidSubject,
  missingBody,
  invalidBody,
  invalidReplyThread,
  invalidSourceReference,
  invalidAttachmentMetadata,
  tooManyAttachments,
  invalidProviderAccountAlias,
}

class AgentEmailDraftValidation {
  const AgentEmailDraftValidation(this.issues);

  final List<AgentEmailDraftValidationIssue> issues;

  bool get isValid => issues.isEmpty;

  bool has(AgentEmailDraftValidationIssue issue) => issues.contains(issue);

  bool get hasRecipientError =>
      has(AgentEmailDraftValidationIssue.missingRecipient) ||
      has(AgentEmailDraftValidationIssue.invalidRecipient) ||
      has(AgentEmailDraftValidationIssue.tooManyRecipients);
}

const _sentinel = Object();
const _maxRecipientCount = 100;
const _maxSubjectChars = 998;
const _maxBodyChars = 500000;
const _maxAliasChars = 120;
const _maxAttachmentCount = 25;
const _maxAttachmentSizeBytes = 100 * 1024 * 1024;

List<AgentEmailDraftAttachmentMetadata> _attachmentsFromJson(Object? value) {
  if (value is! Iterable) return const [];
  return value
      .map(AgentEmailDraftAttachmentMetadata.fromJson)
      .toList(growable: false);
}

List<AgentEmailDraftAttachmentMetadata> _attachmentsFromArguments(
  Object? value,
) {
  if (value is! Iterable) return const [];
  return value
      .map(AgentEmailDraftAttachmentMetadata.fromArguments)
      .toList(growable: false);
}

List<String> _dedupeRecipients(List<String> values) {
  final seen = <String>{};
  final out = <String>[];
  for (final value in values) {
    final normalized = _normalizeEmailAddress(value);
    if (normalized.isEmpty) continue;
    final key = normalized.toLowerCase();
    if (seen.add(key)) out.add(normalized);
  }
  return out;
}

void _validateRecipients(
  List<String> values, {
  required List<AgentEmailDraftValidationIssue> errors,
}) {
  for (final recipient in values) {
    if (!_isValidEmailAddress(recipient) ||
        _looksLikeSecret(recipient) ||
        !_isSafeText(recipient, maxChars: 254)) {
      errors.add(AgentEmailDraftValidationIssue.invalidRecipient);
      return;
    }
  }
}

String _normalizeEmailAddress(String value) {
  return value
      .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

bool _isValidEmailAddress(String value) {
  if (value.isEmpty || value.length > 254) return false;
  if (value.contains('..')) return false;
  if (RegExp(r'[\s\x00-\x1F\x7F]').hasMatch(value)) return false;
  final at = value.indexOf('@');
  if (at <= 0 || at != value.lastIndexOf('@') || at == value.length - 1) {
    return false;
  }
  final local = value.substring(0, at);
  final domain = value.substring(at + 1);
  if (local.length > 64 || domain.length > 253) return false;
  return RegExp(
    r"^[A-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?(?:\.[A-Z0-9](?:[A-Z0-9-]{0,61}[A-Z0-9])?)+$",
    caseSensitive: false,
  ).hasMatch(value);
}

bool _looksLikeSecret(String value) {
  final lower = value.toLowerCase();
  if (RegExp(
        r'\bauthorization\s*:\s*bearer\s+\S+|\bbearer[ \t]+(?:[A-Za-z0-9._~+/-]*[0-9_~+/-][A-Za-z0-9._~+/-]*=*|[A-Za-z0-9]+\.[A-Za-z0-9._~+/-]+)',
        caseSensitive: false,
      ).hasMatch(value) ||
      lower.contains('token=') ||
      lower.contains('api_key') ||
      lower.contains('apikey') ||
      lower.contains('secret=')) {
    return true;
  }
  return RegExp(r'\b(sk|ya29)\-[A-Za-z0-9_-]{16,}\b').hasMatch(value) ||
      RegExp(r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}').hasMatch(value);
}

String _rawText(Object? raw) {
  final value = raw?.toString() ?? '';
  // Keep invalid input intact so load-normalize-validate cannot approve a
  // shortened artifact. Existing callers report the validation issues.
  return value;
}

String _stripUnsafeControls(String value) {
  return value.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]'), '');
}

String? _rawOptionalText(Object? raw) {
  final value = raw?.toString().trim();
  return value == null || value.isEmpty ? null : value;
}

bool _isSafeText(
  String value, {
  required int maxChars,
  bool allowNewlines = false,
}) {
  if (value.length > maxChars) return false;
  final pattern = allowNewlines
      ? RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]')
      : RegExp(r'[\x00-\x1F\x7F]');
  return !pattern.hasMatch(value) && !_looksLikeSecret(value);
}

String? _safeMimeType(Object? raw) {
  final value = raw?.toString().trim().toLowerCase();
  if (value == null || value.isEmpty) return null;
  if (value.length > 127) return null;
  if (!RegExp(r'^[a-z0-9.+_-]+/[a-z0-9.+_-]+$').hasMatch(value)) return null;
  return value;
}

int? _safeSize(Object? raw) {
  final parsed = raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
  if (parsed == null || parsed < 0 || parsed > _maxAttachmentSizeBytes) {
    return null;
  }
  return parsed;
}

int? _rawInt(Object? raw) {
  return raw is num ? raw.toInt() : int.tryParse(raw?.toString() ?? '');
}

String? _safeLocalThreadHandle(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty) return null;
  if (value.length > 64) return null;
  if (!RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(value)) return null;
  if (_looksLikeProviderId(value) || _looksLikeSecret(value)) return null;
  return value;
}

bool _looksLikeProviderId(String value) {
  final lower = value.toLowerCase();
  if (lower.startsWith('gmail_') ||
      lower.startsWith('msg_') ||
      lower.startsWith('evt_')) {
    return true;
  }
  if (RegExp(r'^[0-9a-f]{16,32}$', caseSensitive: false).hasMatch(value)) {
    return true;
  }
  return false;
}

String _normalizeDraftText(
  String value,
  int maxChars, {
  bool trimRight = false,
}) {
  if (value.length > maxChars) return value;
  final cleaned = _stripUnsafeControls(value);
  return trimRight ? cleaned.trimRight() : cleaned.trim();
}
