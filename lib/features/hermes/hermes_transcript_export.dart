// SPDX-License-Identifier: MIT
/// A Hermes chat export carries only what the chat itself shows: who spoke,
/// when, and the visible body. Media bytes, local file names, digests, mime
/// types and every relay/gateway/channel identifier stay out of this model by
/// construction, so no renderer can leak them later.
library;

enum HermesTranscriptSender { you, hermes }

/// One rendered line of a transcript. Sender, time, body — nothing else.
final class HermesTranscriptEntry {
  const HermesTranscriptEntry({
    required this.sender,
    required this.at,
    required this.body,
  });

  final HermesTranscriptSender sender;

  /// Always UTC, so an export is stable across devices and time zones.
  final DateTime at;
  final String body;
}

final class HermesTranscript {
  HermesTranscript({
    required this.title,
    required List<HermesTranscriptEntry> entries,
  }) : entries = List.unmodifiable(entries);

  final String title;
  final List<HermesTranscriptEntry> entries;
}

/// Reads one Hermes conversation as a privacy-safe transcript.
abstract interface class HermesTranscriptExportReader {
  Future<HermesTranscript> readTranscript(int conversationId);
}

/// Labels are literal English, exactly like the local-chat exporters, which
/// hardcode `User`/`Assistant`. Export file content is not localized.
String _markdownLabel(HermesTranscriptSender sender) =>
    sender == HermesTranscriptSender.you ? 'You' : 'Hermes';

String _plainTextLabel(HermesTranscriptSender sender) =>
    sender == HermesTranscriptSender.you ? '[YOU]' : '[HERMES]';

String renderHermesTranscriptMarkdown(HermesTranscript transcript) {
  final buffer = StringBuffer();
  buffer.writeln('## ${transcript.title}');
  buffer.writeln();
  for (final entry in transcript.entries) {
    buffer.writeln(
      '### ${_markdownLabel(entry.sender)} · '
      '${entry.at.toUtc().toIso8601String()}',
    );
    buffer.writeln();
    buffer.writeln(entry.body);
    buffer.writeln();
  }
  return buffer.toString();
}

String renderHermesTranscriptPlainText(HermesTranscript transcript) {
  final buffer = StringBuffer();
  buffer.writeln(transcript.title.toUpperCase());
  buffer.writeln();
  for (final entry in transcript.entries) {
    buffer.writeln(
      '${_plainTextLabel(entry.sender)} '
      '${entry.at.toUtc().toIso8601String()}',
    );
    buffer.writeln(entry.body);
    buffer.writeln();
  }
  return buffer.toString();
}
