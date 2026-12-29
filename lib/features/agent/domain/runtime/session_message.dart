// SPDX-License-Identifier: MIT
import '../../../../../features/workspace/domain/workspace_path.dart';

enum SessionRole { user, assistant, tool, notice }

enum SessionMessageKind {
  normal,
  steer,
  compactionSummary,
  runtimeNudge,
  syntheticToolResult,
  scheduledDelivery,
  notice,
}

enum SessionEffect { none, executed, unknown }

enum SessionToolOutcome { ok, error, denied, cancelled, unknown }

sealed class SessionContentPart {
  const SessionContentPart();
  Map<String, Object?> toJson();
  static SessionContentPart fromJson(Map<String, Object?> json) =>
      switch (json['type']) {
        'text' => SessionTextPart(json['text'] as String),
        'image' => SessionImagePart(
          file: WorkspaceFileRef.fromJson(
            (json['file'] as Map).cast<String, Object?>(),
          ),
          mimeType: json['mime'] as String,
          caption: json['caption'] as String?,
        ),
        'attachment' => SessionAttachmentPart(
          file: WorkspaceFileRef.fromJson(
            (json['file'] as Map).cast<String, Object?>(),
          ),
          fileName: json['fileName'] as String,
          mimeType: json['mime'] as String,
          sizeBytes: json['sizeBytes'] as int,
        ),
        _ => const SessionTextPart('[unsupported content part]'),
      };
}

final class SessionTextPart extends SessionContentPart {
  const SessionTextPart(this.text);
  final String text;
  @override
  Map<String, Object?> toJson() => {'type': 'text', 'text': text};
}

final class SessionImagePart extends SessionContentPart {
  const SessionImagePart({
    required this.file,
    required this.mimeType,
    this.caption,
  });
  final WorkspaceFileRef file;
  final String mimeType;
  final String? caption;
  @override
  Map<String, Object?> toJson() => {
    'type': 'image',
    'file': file.toJson(),
    'mime': mimeType,
    if (caption != null) 'caption': caption,
  };
}

final class SessionAttachmentPart extends SessionContentPart {
  const SessionAttachmentPart({
    required this.file,
    required this.fileName,
    required this.mimeType,
    required this.sizeBytes,
  });
  final WorkspaceFileRef file;
  final String fileName;
  final String mimeType;
  final int sizeBytes;
  @override
  Map<String, Object?> toJson() => {
    'type': 'attachment',
    'file': file.toJson(),
    'fileName': fileName,
    'mime': mimeType,
    'sizeBytes': sizeBytes,
  };
}

class SessionToolCall {
  const SessionToolCall({
    required this.id,
    required this.name,
    required this.argumentsJson,
  });
  final String id;
  final String name;
  final String argumentsJson;
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'arguments': argumentsJson,
  };
  factory SessionToolCall.fromJson(Map<String, Object?> json) =>
      SessionToolCall(
        id: json['id'] as String,
        name: json['name'] as String,
        argumentsJson: json['arguments'] as String,
      );
}

class SessionCitation {
  const SessionCitation({
    required this.url,
    this.title,
    this.startIndex,
    this.endIndex,
  });
  final String url;
  final String? title;
  final int? startIndex;
  final int? endIndex;
  Map<String, Object?> toJson() => {
    'url': url,
    if (title != null) 'title': title,
    if (startIndex != null) 'startIndex': startIndex,
    if (endIndex != null) 'endIndex': endIndex,
  };
  factory SessionCitation.fromJson(Map<String, Object?> json) =>
      SessionCitation(
        url: json['url'] as String,
        title: json['title'] as String?,
        startIndex: json['startIndex'] as int?,
        endIndex: json['endIndex'] as int?,
      );
}

class SessionDisplayMetadata {
  const SessionDisplayMetadata({
    this.hidden = false,
    this.outcome,
    this.durationMs,
    this.citations = const [],
    this.serverToolQueries = const [],
    this.rpcCalls = const [],
    this.extra = const {},
  });
  final bool hidden;
  final SessionToolOutcome? outcome;
  final int? durationMs;
  final List<SessionCitation> citations;
  final List<String> serverToolQueries;
  final List<Map<String, Object?>> rpcCalls;
  final Map<String, Object?> extra;
  Map<String, Object?> toJson() => {
    'hidden': hidden,
    if (outcome != null) 'outcome': outcome!.name,
    if (durationMs != null) 'durationMs': durationMs,
    'citations': citations.map((c) => c.toJson()).toList(),
    'serverToolQueries': serverToolQueries,
    'rpcCalls': rpcCalls,
    'extra': extra,
  };
  factory SessionDisplayMetadata.fromJson(Map<String, Object?> json) =>
      SessionDisplayMetadata(
        hidden: json['hidden'] as bool? ?? false,
        outcome: json['outcome'] == null
            ? null
            : SessionToolOutcome.values.byName(json['outcome'] as String),
        durationMs: json['durationMs'] as int?,
        citations: ((json['citations'] as List?) ?? const [])
            .map(
              (c) =>
                  SessionCitation.fromJson((c as Map).cast<String, Object?>()),
            )
            .toList(),
        serverToolQueries: ((json['serverToolQueries'] as List?) ?? const [])
            .cast<String>(),
        rpcCalls: ((json['rpcCalls'] as List?) ?? const [])
            .map((c) => (c as Map).cast<String, Object?>())
            .toList(),
        extra: ((json['extra'] as Map?) ?? const {}).cast<String, Object?>(),
      );
}

class SessionMessageDraft {
  const SessionMessageDraft({
    required this.role,
    required this.kind,
    required this.content,
    this.toolCalls = const [],
    this.toolCallId,
    this.toolName,
    this.reasoningText,
    this.providerReplay,
    this.copyOfId,
    this.turnRunId,
    this.chatMessageId,
    this.effect = SessionEffect.none,
    this.display = const SessionDisplayMetadata(),
  });
  final SessionRole role;
  final SessionMessageKind kind;
  final List<SessionContentPart> content;
  final List<SessionToolCall> toolCalls;
  final String? toolCallId;
  final String? toolName;
  final String? reasoningText;
  final Map<String, Object?>? providerReplay;
  final int? copyOfId;
  final int? turnRunId;
  final int? chatMessageId;
  final SessionEffect effect;
  final SessionDisplayMetadata display;
}

class SessionMessage {
  const SessionMessage({
    required this.id,
    required this.sessionId,
    required this.seq,
    required this.role,
    required this.kind,
    required this.content,
    this.toolCalls = const [],
    this.toolCallId,
    this.toolName,
    this.reasoningText,
    this.providerReplay,
    required this.active,
    this.copyOfId,
    this.turnRunId,
    this.chatMessageId,
    this.effect = SessionEffect.none,
    this.display = const SessionDisplayMetadata(),
    required this.createdAt,
  });
  final int id;
  final int sessionId;
  final int seq;
  final SessionRole role;
  final SessionMessageKind kind;
  final List<SessionContentPart> content;
  final List<SessionToolCall> toolCalls;
  final String? toolCallId;
  final String? toolName;
  final String? reasoningText;
  final Map<String, Object?>? providerReplay;
  final bool active;
  final int? copyOfId;
  final int? turnRunId;
  final int? chatMessageId;
  final SessionEffect effect;
  final SessionDisplayMetadata display;
  final DateTime createdAt;

  String get text =>
      content.whereType<SessionTextPart>().map((p) => p.text).join('\n\n');
  bool get hasToolCalls =>
      role == SessionRole.assistant && toolCalls.isNotEmpty;
  bool get isSentToModel =>
      role != SessionRole.notice && kind != SessionMessageKind.notice;
  Map<String, Object?> toJson() => {
    'id': id,
    'sessionId': sessionId,
    'seq': seq,
    'role': role.name,
    'kind': kind.name,
    'content': content.map((p) => p.toJson()).toList(),
    'toolCalls': toolCalls.map((c) => c.toJson()).toList(),
    if (toolCallId != null) 'toolCallId': toolCallId,
    if (toolName != null) 'toolName': toolName,
    if (reasoningText != null) 'reasoningText': reasoningText,
    if (providerReplay != null) 'providerReplay': providerReplay,
    'active': active,
    if (copyOfId != null) 'copyOfId': copyOfId,
    if (turnRunId != null) 'turnRunId': turnRunId,
    if (chatMessageId != null) 'chatMessageId': chatMessageId,
    'effect': effect.name,
    'display': display.toJson(),
    'createdAt': createdAt.toIso8601String(),
  };
  factory SessionMessage.fromJson(Map<String, Object?> json) => SessionMessage(
    id: json['id'] as int,
    sessionId: json['sessionId'] as int,
    seq: json['seq'] as int,
    role: SessionRole.values.byName(json['role'] as String),
    kind: SessionMessageKind.values.byName(json['kind'] as String),
    content: (json['content'] as List)
        .map(
          (p) =>
              SessionContentPart.fromJson((p as Map).cast<String, Object?>()),
        )
        .toList(),
    toolCalls: ((json['toolCalls'] as List?) ?? const [])
        .map(
          (c) => SessionToolCall.fromJson((c as Map).cast<String, Object?>()),
        )
        .toList(),
    toolCallId: json['toolCallId'] as String?,
    toolName: json['toolName'] as String?,
    reasoningText: json['reasoningText'] as String?,
    providerReplay: (json['providerReplay'] as Map?)?.cast<String, Object?>(),
    active: json['active'] as bool,
    copyOfId: json['copyOfId'] as int?,
    turnRunId: json['turnRunId'] as int?,
    chatMessageId: json['chatMessageId'] as int?,
    effect: SessionEffect.values.byName(json['effect'] as String? ?? 'none'),
    display: SessionDisplayMetadata.fromJson(
      (json['display'] as Map? ?? const {}).cast<String, Object?>(),
    ),
    createdAt: DateTime.parse(json['createdAt'] as String),
  );
}
