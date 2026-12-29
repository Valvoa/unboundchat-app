// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import 'model_tool_text.dart';
import 'session_image_budget.dart';

import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../services/api/openrouter/openrouter_client.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// Loads an image for a model request when it is still available.
abstract interface class SessionMediaResolver {
  Future<ImageAttachment?> image(SessionImagePart part);
}

/// Selected attachment text, with what the model must know about its cuts.
final class SessionAttachmentText {
  const SessionAttachmentText({
    required this.text,
    required this.totalLength,
    this.note,
  }) : unreadable = false;

  /// The file exists, but no text can be extracted from it.
  const SessionAttachmentText.unreadable()
    : text = '',
      totalLength = 0,
      note = null,
      unreadable = true;

  /// At most the first 30,000 lines of the selected text.
  final String text;

  /// `String.length` of the whole selected text, before any cut.
  final int totalLength;

  /// Extraction note of the actual bytes; never set for a legacy preview.
  final String? note;

  final bool unreadable;
}

/// Reads attachment text for providers that need inline content.
/// `null` means the attachment is unavailable.
abstract interface class SessionAttachmentTextResolver {
  Future<SessionAttachmentText?> text(SessionAttachmentPart part);
}

const _attachmentBodyLimit = 60000;

/// Matches the whitespace `String.trim` removes, without copying the text.
bool _hasReadableText(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    final whitespace =
        (unit >= 0x09 && unit <= 0x0D) ||
        unit == 0x20 ||
        unit == 0x85 ||
        unit == 0xA0 ||
        unit == 0x1680 ||
        (unit >= 0x2000 && unit <= 0x200A) ||
        unit == 0x2028 ||
        unit == 0x2029 ||
        unit == 0x202F ||
        unit == 0x205F ||
        unit == 0x3000 ||
        unit == 0xFEFF;
    if (!whitespace) return true;
  }
  return false;
}

String _inlineAttachment(
  SessionAttachmentPart part,
  SessionAttachmentText? extracted,
) {
  if (extracted == null) {
    return '[Attached file unavailable: ${part.file.path.display}]';
  }
  if (extracted.unreadable) {
    return '[Attached file could not be read: ${part.file.path.display}]';
  }
  final SessionAttachmentText(:text, :totalLength, :note) = extracted;
  final name = part.file.path.name;
  if (text.length == totalLength && !_hasReadableText(text)) {
    AppLogger.instance.event(
      LogEvents.agentRuntimeSerializationDegraded,
      fields: {'repair': LogValue.token('attachment_no_text')},
    );
    return note == null
        ? '[Attached file has no readable text: $name]'
        : '[Attached file has no readable text: $name — $note]';
  }
  var end = text.length;
  if (end > _attachmentBodyLimit) {
    end = _attachmentBodyLimit;
    // Never leave half of a surrogate pair at the cut.
    final last = text.codeUnitAt(end - 1);
    if (last >= 0xD800 && last <= 0xDBFF) end--;
  }
  final result = StringBuffer('[Attached file: $name]\n')
    ..write(end == text.length ? text : text.substring(0, end));
  if (end < totalLength) {
    result.write(
      '\n[Attached file truncated: sent the first $end of $totalLength '
      'characters of the extracted text; the rest was not sent.]',
    );
    AppLogger.instance.event(
      LogEvents.agentRuntimeSerializationDegraded,
      fields: {'repair': LogValue.token('attachment_truncated')},
    );
  }
  if (note != null) result.write('\n[Attached file note: $note]');
  return result.toString();
}

/// Converts stored session messages to provider-facing chat messages.
class SessionWireSerializer {
  const SessionWireSerializer({
    required SessionMediaResolver media,
    SessionAttachmentTextResolver? attachments,
  }) : _media = media,
       _attachments = attachments;
  final SessionMediaResolver _media;
  final SessionAttachmentTextResolver? _attachments;

  Object? _sort(Object? value) {
    if (value is Map) {
      final keys = value.keys.cast<String>().toList()..sort();
      return {for (final key in keys) key: _sort(value[key])};
    }
    if (value is List) return value.map(_sort).toList();
    return value;
  }

  String canonicalArguments(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map ? jsonEncode(_sort(decoded)) : '{}';
    } on FormatException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeSerializationDegraded,
        fields: {'repair': LogValue.token('arguments_json')},
      );
      return '{}';
    }
  }

  Future<ChatMessage> _message(
    SessionMessage row,
    UnifiedModel model,
    bool attachmentsAsText,
    bool supportsTools,
    SessionImageBudget imageBudget,
    int toolTextRemaining,
  ) async {
    final texts = <String>[];
    final images = <ImageAttachment>[];
    for (final part in row.content) {
      switch (part) {
        case SessionTextPart(:final text):
          texts.add(text);
        case SessionImagePart(:final file):
          final resolved = imageBudget.image(part);
          if (!model.supportsVision) {
            texts.add(
              '[image: ${file.path.display} — not visible to this model]',
            );
          } else if (imageBudget.omission(part) case final note?) {
            texts.add(note);
          } else if (resolved == null) {
            texts.add('[image unavailable: ${file.path.display}]');
          } else {
            images.add(resolved);
            if (part.caption case final caption?) texts.add(caption);
          }
        case SessionAttachmentPart(
          :final file,
          :final mimeType,
          :final sizeBytes,
        ):
          // Audio already has speech text in the user row. A document reader
          // cannot decode it, and the original stays available for playback.
          if (mimeType.toLowerCase().startsWith('audio/')) {
            texts.add(
              supportsTools && !attachmentsAsText
                  ? '[Audio file: ${file.path.display} — use transcribe_audio for speech]'
                  : '[Audio file: ${file.path.display}]',
            );
          } else if (attachmentsAsText) {
            texts.add(_inlineAttachment(part, await _attachments?.text(part)));
          } else {
            final size = sizeBytes < 1024
                ? '$sizeBytes B'
                : sizeBytes < 1048576
                ? '${(sizeBytes / 1024).toStringAsFixed(1)} KB'
                : '${(sizeBytes / 1048576).toStringAsFixed(1)} MB';
            texts.add(
              '[Attached file: ${file.path.display} ($mimeType, $size) — read it with read_file]',
            );
          }
      }
    }
    if (!supportsTools && row.toolCalls.isNotEmpty) {
      texts.addAll(
        row.toolCalls.map(
          (call) =>
              '[Tool call: ${call.name}] ${canonicalArguments(call.argumentsJson)}',
        ),
      );
    }
    if (!supportsTools && row.role == SessionRole.tool) {
      texts.insert(0, '[Tool result: ${row.toolName ?? 'tool'}]');
    }
    return ChatMessage(
      role: row.role == SessionRole.tool
          ? supportsTools
                ? 'tool'
                : 'user'
          : row.role.name,
      content: row.role == SessionRole.tool
          ? boundModelToolText(
              texts.join('\n\n'),
              limit: math.min(modelToolResultChars, toolTextRemaining),
              reference: 'session tool result ${row.toolCallId ?? row.id}',
            )
          : texts.join('\n\n'),
      images: images,
      toolCallId: supportsTools ? row.toolCallId : null,
      providerReplay:
          supportsTools &&
              row.providerReplay != null &&
              row.providerReplay!['provider'] == model.provider.name &&
              row.providerReplay!['modelId'] == model.id
          ? row.providerReplay
          : null,
      toolCalls: !supportsTools || row.toolCalls.isEmpty
          ? null
          : [
              for (final call in row.toolCalls)
                {
                  'id': call.id,
                  'type': 'function',
                  'function': {
                    'name': call.name,
                    'arguments': canonicalArguments(call.argumentsJson),
                  },
                },
            ],
    );
  }

  Future<List<ChatMessage>> toChatMessages({
    required String systemPrompt,
    required List<SessionMessage> active,
    List<SessionMessage> ephemeralPrefix = const [],
    required UnifiedModel model,
    required bool attachmentsAsText,
    required bool supportsTools,
  }) async {
    final output = <ChatMessage>[
      ChatMessage(role: 'system', content: systemPrompt),
    ];
    final pending = <String>[];
    final turnChars = <Object, int>{};
    Object pendingTurnKey = ('user', 0);
    void missing() {
      for (final id in pending) {
        final content = boundModelToolText(
          '{"error":"result unavailable","outcome":"unknown","note":"Verify the current state before retrying this action."}',
          limit: modelTurnToolChars - (turnChars[pendingTurnKey] ?? 0),
          reference: 'missing tool result $id',
        );
        turnChars[pendingTurnKey] =
            (turnChars[pendingTurnKey] ?? 0) + content.length;
        output.add(ChatMessage(role: 'tool', content: content, toolCallId: id));
        AppLogger.instance.event(
          LogEvents.agentRuntimeSessionPairingDegraded,
          fields: {'missingCount': LogValue.count(1)},
        );
      }
      pending.clear();
    }

    final rows = <SessionMessage>[];
    final visibleCalls = <String>[];
    for (final row in [...ephemeralPrefix, ...active]) {
      if (!row.active || !row.isSentToModel) continue;
      if (supportsTools && row.role == SessionRole.tool) {
        if (!visibleCalls.remove(row.toolCallId)) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeSessionPairingDegraded,
            fields: {'repair': LogValue.token('unmatched_tool_result')},
          );
          continue;
        }
      } else if (supportsTools) {
        visibleCalls
          ..clear()
          ..addAll(row.toolCalls.map((call) => call.id));
      }
      rows.add(row);
    }
    final imageBudget = SessionImageBudget();
    if (model.supportsVision) {
      await imageBudget.prepare(rows, _media.image);
    }
    Object implicitTurn = 0;
    for (final row in rows) {
      if (row.role == SessionRole.user) implicitTurn = row.id;
      final turnKey = row.turnRunId == null
          ? ('user', implicitTurn)
          : ('run', row.turnRunId);
      if (row.role != SessionRole.tool && pending.isNotEmpty) missing();
      final separatorChars =
          row.role == SessionRole.tool &&
              !supportsTools &&
              output.length > 1 &&
              output.last.role == 'user' &&
              output.last.content.isNotEmpty
          ? 2
          : 0;
      final message = await _message(
        row,
        model,
        attachmentsAsText,
        supportsTools,
        imageBudget,
        modelTurnToolChars - (turnChars[turnKey] ?? 0) - separatorChars,
      );
      // Failed/imported placeholders are not assistant answers. Replaying an
      // empty assistant can make every later send fail provider validation.
      if (message.role == 'assistant' &&
          message.content.trim().isEmpty &&
          message.images.isEmpty &&
          (message.toolCalls?.isEmpty ?? true)) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeSerializationDegraded,
          fields: {'repair': LogValue.token('empty_assistant')},
        );
        continue;
      }
      if (row.role == SessionRole.tool) {
        turnChars[turnKey] =
            (turnChars[turnKey] ?? 0) +
            message.content.length +
            (message.content.isNotEmpty ? separatorChars : 0);
      }
      if (row.role == SessionRole.tool && supportsTools) {
        pending.remove(row.toolCallId);
        output.add(message);
        continue;
      }
      if (message.role == 'user' &&
          output.length > 1 &&
          output.last.role == 'user') {
        final previous = output.removeLast();
        output.add(
          ChatMessage(
            role: 'user',
            content: [
              previous.content,
              message.content,
            ].where((s) => s.isNotEmpty).join('\n\n'),
            images: [...previous.images, ...message.images],
          ),
        );
      } else {
        output.add(message);
      }
      if (supportsTools && row.toolCalls.isNotEmpty) {
        pendingTurnKey = turnKey;
        pending.addAll(row.toolCalls.map((call) => call.id));
      }
    }
    if (pending.isNotEmpty) missing();
    return _repairToolIdentities(output);
  }

  /// Old/corrupt rows can predate writer normalization. An ambiguous ID cannot
  /// establish which action a result describes; omit both, never invent success.
  /// Reuse across separate completed cohorts is unambiguous: rename the later
  /// call and its result together, preserving the actual historical outcome.
  List<ChatMessage> _repairToolIdentities(List<ChatMessage> messages) {
    final result = <ChatMessage>[];
    var omitted = <String?>{};
    var renamed = <String, String>{};
    final seen = <String>{};
    // Reserve original IDs before allocating replacements, including IDs in
    // later cohorts. Trimming must not introduce a collision with a saved ID.
    final reserved = {
      for (final message in messages)
        for (final call in message.toolCalls ?? const <Map<String, dynamic>>[])
          call['id'] as String,
    };
    var nextId = 0;
    final idPattern = RegExp(r'^[A-Za-z0-9_-]{1,96}$');
    final namePattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
    for (final message in messages) {
      if (message.role == 'tool' && omitted.contains(message.toolCallId)) {
        continue;
      }
      if (message.role == 'tool' && renamed.containsKey(message.toolCallId)) {
        result.add(
          ChatMessage(
            role: message.role,
            content: message.content,
            sourceData: message.sourceData,
            images: message.images,
            files: message.files,
            audioFiles: message.audioFiles,
            toolCallId: renamed[message.toolCallId],
          ),
        );
        continue;
      }
      final calls = message.toolCalls;
      if (calls == null || calls.isEmpty) {
        result.add(message);
        continue;
      }
      final counts = <String?, int>{};
      for (final call in calls) {
        final id = call['id'] as String?;
        counts[id] = (counts[id] ?? 0) + 1;
      }
      omitted = {
        for (final call in calls)
          if (counts[call['id']] != 1 ||
              !idPattern.hasMatch(call['id'] as String? ?? '') ||
              !namePattern.hasMatch(
                (call['function'] as Map)['name'] as String? ?? '',
              ))
            call['id'] as String?,
      };
      renamed = {};
      final kept = <Map<String, dynamic>>[];
      for (final call in calls) {
        final id = call['id'] as String;
        if (omitted.contains(id)) continue;
        if (!seen.add(id)) {
          String replacement;
          do {
            replacement = 'history_call_${nextId++}';
          } while (!reserved.add(replacement));
          renamed[id] = replacement;
          seen.add(replacement);
          kept.add({...call, 'id': replacement});
        } else {
          kept.add(call);
        }
      }
      if (renamed.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeSerializationDegraded,
          fields: {
            'repair': LogValue.token('duplicate_tool_identity'),
            'count': LogValue.count(renamed.length),
          },
        );
      }
      if (omitted.isEmpty && renamed.isEmpty) {
        result.add(message);
        continue;
      }
      result.add(
        ChatMessage(
          role: message.role,
          content: omitted.isEmpty
              ? message.content
              : '${message.content}\n[Historical tool call omitted: invalid or ambiguous identity; outcome unknown. Verify current state before retrying.]'
                    .trim(),
          sourceData: message.sourceData,
          images: message.images,
          files: message.files,
          audioFiles: message.audioFiles,
          toolCalls: kept.isEmpty ? null : kept,
          // Altered call cohorts cannot retain provider-owned encrypted replay.
        ),
      );
      if (omitted.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeSerializationDegraded,
          fields: {
            'repair': LogValue.token('invalid_tool_identity'),
            'count': LogValue.count(omitted.length),
          },
        );
      }
    }
    return result;
  }

  /// Mirrors the current Codex Responses input until its transport owns replay.
  List<Map<String, Object?>> toResponsesInputForTest(
    List<ChatMessage> messages,
  ) {
    final result = <Map<String, Object?>>[];
    for (final message in messages) {
      if (message.role == 'system' || message.role == 'developer') continue;
      if (message.role == 'tool') {
        if (message.toolCallId == null) continue;
        result.add({
          'type': 'function_call_output',
          'call_id': message.toolCallId,
          'output': message.images.isEmpty
              ? message.content
              : [
                  if (message.content.isNotEmpty)
                    {'type': 'input_text', 'text': message.content},
                  for (final image in message.images)
                    {'type': 'input_image', 'image_url': image.dataUrl},
                ],
        });
        continue;
      }
      for (final call in message.toolCalls ?? const <Map<String, dynamic>>[]) {
        final function = call['function'];
        if (function is! Map) continue;
        result.add({
          'type': 'function_call',
          'call_id': call['id'],
          'name': function['name'],
          'arguments': function['arguments'],
        });
      }
      if (message.content.isEmpty && message.images.isEmpty) continue;
      result.add({
        'role': message.role,
        'content': [
          if (message.content.isNotEmpty)
            {
              'type': message.role == 'assistant'
                  ? 'output_text'
                  : 'input_text',
              'text': message.content,
            },
          for (final image in message.images)
            {'type': 'input_image', 'image_url': image.dataUrl},
        ],
      });
    }
    return result;
  }
}
