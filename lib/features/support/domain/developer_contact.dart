// SPDX-License-Identifier: MIT
/// Reasons a user can pick when contacting the developer.
///
/// Each value carries a stable snake_case [storageValue] that is what gets
/// written to Supabase — renaming the Dart identifier must never change the
/// stored string.
enum ContactReason {
  bug('bug'),
  featureRequest('feature_request'),
  question('question'),
  feedback('feedback'),
  billing('billing'),
  reportAiContent('report_ai_content'),
  other('other');

  const ContactReason(this.storageValue);

  final String storageValue;
}

/// Where the contact sheet was opened from.
enum ContactSource {
  messageActions('message_actions'),
  settings('settings');

  const ContactSource(this.storageValue);

  final String storageValue;
}

/// Privacy-minimal payload for a "Contact developer" submission.
///
/// Mirrors the shape of the former AI-content report payload but adds two
/// separately chosen attachments: [diagnostics], the metadata-only projection
/// of the recent log (no message text), and [logs], the log text itself
/// (already redacted upstream by `AppLogger`/`SensitiveDataRedactor`).
class DeveloperContactPayload {
  /// Native context limits enforced by the support Worker.
  static const Map<String, int> supportContextLimits = {
    'device_id': 128,
    'session_id': 128,
    'app_version': 64,
    'platform': 64,
    'os_version': 200,
    'locale': 32,
    'reason': 64,
    'provider': 120,
    'model_id': 200,
    'message_role': 32,
    'message_status': 32,
  };

  static const int maxReplyEmailCharacters = 254;
  static const int maxContentExcerptCharacters = 4000;
  static const int maxUserNoteCharacters = 2000;
  static const int maxImageUrlCharacters = 1024;
  static const int maxVersionCharacters = 64;
  static const int maxMetadataCharacters = 200;

  /// Cap for the attached log excerpt. Logs longer than this keep their
  /// **tail** (the most recent lines) since that is where the failure that
  /// prompted the report usually lives.
  static const int maxLogCharacters = 100000;

  /// Tighter cap used when the log tail is embedded in the bounded support
  /// request. Keeps the **tail** like [maxLogCharacters] but small enough for
  /// the support processor and downstream email delivery.
  static const int maxLogCharactersEmail = 20000;

  /// Share of [maxLogCharactersEmail] the diagnostics keep when the log text
  /// is attached too, so both sections together stay inside the same budget.
  static const int maxDiagnosticsCharactersWithLogs = 5000;

  const DeveloperContactPayload({
    required this.replyEmail,
    required this.reason,
    required this.source,
    required this.contentTruncated,
    required this.logsIncluded,
    required this.logsTruncated,
    this.diagnosticsIncluded = false,
    this.diagnostics,
    this.userNote,
    this.contentExcerpt,
    this.imageUrl,
    this.logs,
    this.appVersion,
    this.platform,
    this.osVersion,
    this.locale,
    this.deviceId,
    this.sessionId,
    this.provider,
    this.modelId,
    this.messageRole,
    this.messageStatus,
  });

  factory DeveloperContactPayload.build({
    required String replyEmail,
    required ContactReason reason,
    required ContactSource source,
    String? userNote,
    String? content,
    String? imageUrl,
    String? logs,
    bool logsIncluded = false,
    String? diagnostics,
    bool diagnosticsIncluded = false,
    String? appVersion,
    String? platform,
    String? osVersion,
    String? locale,
    String? deviceId,
    String? sessionId,
    String? modelId,
    String? messageRole,
    String? messageStatus,
  }) {
    if (!isValidReplyEmail(replyEmail)) {
      throw ArgumentError('A valid reply email is required');
    }
    final excerpt = contentExcerptFrom(content);
    final logExcerpt = logsIncluded ? logsExcerptFrom(logs) : null;
    final boundedModelId = _boundedOptional(modelId, maxMetadataCharacters);
    return DeveloperContactPayload(
      replyEmail: replyEmail.trim(),
      reason: reason,
      source: source,
      userNote: normalizedUserNote(userNote),
      contentExcerpt: excerpt,
      contentTruncated: _isTruncated(content, maxContentExcerptCharacters),
      imageUrl: _boundedOptional(imageUrl, maxImageUrlCharacters),
      logs: logExcerpt,
      logsIncluded: logsIncluded,
      logsTruncated: logsIncluded && _isTruncated(logs, maxLogCharacters),
      diagnosticsIncluded: diagnosticsIncluded,
      diagnostics: diagnosticsIncluded
          ? logsExcerptFrom(diagnostics, maxCharacters: maxLogCharactersEmail)
          : null,
      appVersion: _boundedOptional(appVersion, maxVersionCharacters),
      platform: _boundedOptional(platform, maxVersionCharacters),
      osVersion: _boundedOptional(osVersion, maxMetadataCharacters),
      locale: _boundedOptional(locale, maxVersionCharacters),
      deviceId: _boundedOptional(deviceId, maxVersionCharacters),
      sessionId: _boundedOptional(sessionId, maxVersionCharacters),
      provider: providerFromModelId(boundedModelId),
      modelId: boundedModelId,
      messageRole: _boundedOptional(messageRole, maxVersionCharacters),
      messageStatus: _boundedOptional(messageStatus, maxVersionCharacters),
    );
  }

  final String replyEmail;
  final ContactReason reason;
  final ContactSource source;
  final String? userNote;
  final String? contentExcerpt;
  final bool contentTruncated;
  final String? imageUrl;
  final String? logs;
  final bool logsIncluded;
  final bool logsTruncated;

  /// Whether the person chose to attach the metadata-only diagnostics.
  final bool diagnosticsIncluded;

  /// Metadata-only projection of the recent log: event names, error codes
  /// and times, never message text.
  final String? diagnostics;
  final String? appVersion;
  final String? platform;
  final String? osVersion;
  final String? locale;
  final String? deviceId;
  final String? sessionId;
  final String? provider;
  final String? modelId;
  final String? messageRole;
  final String? messageStatus;

  /// Builds the exact native payload accepted by the support processor.
  /// Metadata is also sent as bounded context while the human-readable
  /// [message] body stays intact. The log tail uses [maxLogCharactersEmail].
  Map<String, dynamic> toSupportRequestFields() {
    if (!isValidReplyEmail(replyEmail)) {
      throw ArgumentError('A valid reply email is required');
    }
    return {
      'replyEmail': replyEmail.trim(),
      'subject':
          '[UnboundChat] ${reason.storageValue} · '
          '${appVersion ?? '?'} · ${platform ?? '?'}',
      'message': _emailBody(),
      'context': _supportContext(),
    };
  }

  Map<String, String> _supportContext() {
    final candidates = <String, String?>{
      'device_id': deviceId,
      'session_id': sessionId,
      'app_version': appVersion,
      'platform': platform,
      'os_version': osVersion,
      'locale': locale,
      'reason': reason.storageValue,
      'provider': provider,
      'model_id': modelId,
      'message_role': messageRole,
      'message_status': messageStatus,
    };
    final context = <String, String>{};
    for (final entry in candidates.entries) {
      final value = entry.value?.trim();
      if (value == null ||
          value.isEmpty ||
          value.length > supportContextLimits[entry.key]! ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
        continue;
      }
      context[entry.key] = value;
    }
    return context;
  }

  String _emailBody() {
    final buffer = StringBuffer()
      ..writeln('Reason: ${reason.storageValue}')
      ..writeln('Source: ${source.storageValue}');

    void line(String label, Object? value) {
      if (value == null) return;
      if (value is String && value.trim().isEmpty) return;
      buffer.writeln('$label: $value');
    }

    line('Reply email', replyEmail.trim());
    line('User note', userNote);
    buffer.writeln();
    line('App version', appVersion);
    line('Platform', platform);
    line('OS version', osVersion);
    line('Locale', locale);
    line('Device ID', deviceId);
    line('Session ID', sessionId);
    line('Provider', provider);
    line('Model', modelId);
    line('Message role', messageRole);
    line('Message status', messageStatus);

    final content = contentExcerpt;
    if (content != null && content.isNotEmpty) {
      buffer
        ..writeln()
        ..writeln(
          '--- REPORTED MESSAGE${contentTruncated ? ' (truncated)' : ''} ---',
        )
        ..writeln(content);
    }
    line('Image URL', imageUrl);

    var logBudget = maxLogCharactersEmail;
    if (diagnosticsIncluded) {
      final tail = logsExcerptFrom(
        diagnostics,
        maxCharacters: logsIncluded
            ? maxDiagnosticsCharactersWithLogs
            : maxLogCharactersEmail,
      );
      if (logsIncluded) logBudget -= maxDiagnosticsCharactersWithLogs;
      buffer
        ..writeln()
        ..writeln('--- DIAGNOSTICS ---')
        ..writeln(tail ?? '(none)');
    }

    if (logsIncluded) {
      final tail = logsExcerptFrom(logs, maxCharacters: logBudget);
      buffer
        ..writeln()
        ..writeln('--- LOGS (tail${logsTruncated ? ', truncated' : ''}) ---')
        ..writeln(tail ?? '(none)');
    }

    return buffer.toString().trimRight();
  }

  static String? contentExcerptFrom(
    String? content, {
    int maxCharacters = maxContentExcerptCharacters,
  }) {
    final normalized = _normalizedOptional(content);
    if (normalized == null) return null;
    if (normalized.length <= maxCharacters) return normalized;
    return normalized.substring(0, maxCharacters);
  }

  /// Returns the trailing [maxCharacters] of [logs] (most recent output),
  /// or null when there is nothing to attach.
  static String? logsExcerptFrom(
    String? logs, {
    int maxCharacters = maxLogCharacters,
  }) {
    final normalized = _normalizedOptional(logs);
    if (normalized == null) return null;
    if (normalized.length <= maxCharacters) return normalized;
    return normalized.substring(normalized.length - maxCharacters);
  }

  static String? normalizedUserNote(String? note) {
    final normalized = _normalizedOptional(note);
    if (normalized == null) return null;
    if (normalized.length <= maxUserNoteCharacters) return normalized;
    return normalized.substring(0, maxUserNoteCharacters);
  }

  /// Checks a single reply address without accepting header control characters.
  /// Keep this contract aligned with the native support Worker validator.
  static bool isValidReplyEmail(String value) {
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) return false;
    final email = value.trim();
    return email.length <= maxReplyEmailCharacters &&
        RegExp(
          r'^[^\s@<>(),;:"\\]+@[^\s@<>(),;:"\\]+\.[^\s@<>(),;:"\\]+$',
        ).hasMatch(email);
  }

  static String? providerFromModelId(String? modelId) {
    final normalized = _normalizedOptional(modelId);
    if (normalized == null || !normalized.contains('/')) return null;
    final provider = normalized.split('/').first.trim();
    return provider.isEmpty ? null : provider;
  }

  static bool _isTruncated(String? value, int maxCharacters) {
    final normalized = _normalizedOptional(value);
    return normalized != null && normalized.length > maxCharacters;
  }

  static String? _normalizedOptional(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  static String? _boundedOptional(String? value, int maxCharacters) {
    final normalized = _normalizedOptional(value);
    if (normalized == null || normalized.length <= maxCharacters) {
      return normalized;
    }
    return normalized.substring(0, maxCharacters);
  }
}
