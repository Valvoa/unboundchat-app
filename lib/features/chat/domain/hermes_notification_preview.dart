// SPDX-License-Identifier: MIT
import '../../hermes/hermes_messenger.dart' show hermesLimitedCopyMarker;
import 'conversation_unread.dart';
import 'hermes_cron_delivery.dart';
import 'hermes_message_buttons.dart';
import 'hermes_tool_activity.dart';
import 'ui_blocks/ui_blocks_plain_text.dart';

// Bound regex work before normalization, with lookahead beyond the 160-code-unit
// display budget. Unclosed Markdown can otherwise make regex searches quadratic.
const _normalizationCodepointLimit = 1024;

/// Bounded local notification content. This never belongs in a push payload.
final class HermesNotificationPreview {
  const HermesNotificationPreview({
    required this.eventClass,
    required this.title,
    required this.sender,
    this.text,
    this.mediaKind,
  });
  final String eventClass;
  final String title;
  final String sender;
  final String? text;
  final String? mediaKind;
}

HermesNotificationPreview? buildHermesNotificationPreview({
  required bool inboundAssistant,
  required String title,
  required String text,
  bool markdown = false,
  String sender = '',
  String? promptBody,
  String? mediaKind,
}) {
  // Use the chat-list answer rule so progress cannot alert through a
  // different surface. Authenticated input requests and media need attention.
  if (!inboundAssistant ||
      !ConversationUnread.hermesHasVisibleContent(
        text,
        hasPrompt: promptBody != null,
        hasMedia: mediaKind != null,
      )) {
    return null;
  }
  if (text.startsWith(hermesLimitedCopyMarker)) {
    text = text.substring(hermesLimitedCopyMarker.length);
  }
  text = parseHermesCronDelivery(text)?.body ?? text;
  final buttons = parseHermesMessageButtons(text);
  text = buttons?.body ?? text;
  final activity = parseHermesToolActivity(text);
  // Mixed bubbles keep their answer words, without raw tool signatures or
  // stock's explicitly marked thinking lines. Never strip a prompt's question.
  var body = promptBody ?? activity?.proseText ?? text;
  if (promptBody == null) {
    body = body
        .split('\n')
        .where((line) => !line.trim().startsWith('💬 '))
        .join('\n');
    if (body.trim().isEmpty && buttons != null) {
      body = buttons.rows.expand((row) => row).map((b) => b.text).join(' · ');
    }
  }
  final visible = _visible(
    uiBlocksToPlainText(body, preview: true, previewFallback: title),
    markdown || promptBody != null,
  );
  if (mediaKind == null && visible.isEmpty) return null;
  return HermesNotificationPreview(
    eventClass: promptBody == null ? 'final' : 'needs_input',
    title: _limit(title, 80),
    sender: _limit(sender, 40),
    text: mediaKind == null ? _limit(visible, 160) : null,
    mediaKind: mediaKind,
  );
}

String _limit(String value, int count) {
  final text = _normalizationPrefix(
    value,
  ).replaceAll(RegExp(r'\s+'), ' ').trim();
  var end = 0;
  for (final rune in text.runes) {
    final size = rune > 0xffff ? 2 : 1;
    if (end + size > count) break;
    end += size;
  }
  return text.substring(0, end);
}

String _normalizationPrefix(String value) =>
    value.length <= _normalizationCodepointLimit
    ? value
    : String.fromCharCodes(value.runes.take(_normalizationCodepointLimit));

String _visible(String value, bool markdown) {
  value = _normalizationPrefix(value);
  if (markdown) {
    value = value
        .replaceAllMapped(RegExp(r'!?\[([^\]]*)\]\([^)]*\)'), (m) => m[1]!)
        .replaceAll(
          RegExp(r'^\s{0,3}(?:#{1,6}\s+|>\s?|[-+*]\s+)', multiLine: true),
          '',
        )
        .replaceAll(RegExp(r'^```[^\n]*$', multiLine: true), '')
        .replaceAllMapped(RegExp(r'(\*\*|__|~~|`|\*)(.+?)\1'), (m) => m[2]!)
        .replaceAllMapped(
          RegExp(r'(^|\W)_([^_]+)_(?=\W|$)'),
          (m) => '${m[1]}${m[2]}',
        );
  }
  return value.replaceAll(RegExp(r'\s+'), ' ').trim();
}
