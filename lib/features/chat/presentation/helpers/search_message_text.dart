// SPDX-License-Identifier: MIT
import '../../../../core/database/database.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/utils/markdown_details.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../l10n/app_localizations.dart';
import '../../domain/repositories/message_repository.dart';
import '../../domain/ui_blocks/ui_blocks_plain_text.dart';
import '../widgets/search_display_text.dart';

/// Screen-owned rendered text. Edits replace entries; queries never parse again.
/// Exact content is part of the key so hash collisions cannot keep stale text.
final class SearchMessageTextCache {
  /// Counts real text projections, independently of cache hits or queries.
  static int computations = 0;
  final _entries = <int, ({String source, bool markdown, String text})>{};
  AppLocalizations? _labels;

  void useLabels(AppLocalizations labels) {
    if (_labels?.localeName == labels.localeName) return;
    clear();
    _labels = labels;
  }

  void clear() => _entries.clear();

  String textFor(Message message, {bool? markdown, String? contentOverride}) {
    final source = contentOverride ?? message.content;
    final renderMarkdown = markdown ?? message.role != MessageRole.user;
    final old = _entries[message.id];
    if (old != null && old.source == source && old.markdown == renderMarkdown) {
      return old.text;
    }
    computations++;
    // Plain bubbles normalize line endings and add layout breaks too. Their
    // offsets must index that same string, including its invisible breaks.
    final safe = Utf16Sanitizer.prepareForTextLayout(source);
    final text = UiWorkContext.measure(
      UiWorkKind.transcriptProjection,
      () => renderMarkdown
          ? SearchDisplayText.markdown(
              markdownDetailsCopyText(
                uiBlocksToPlainText(
                  safe,
                  style: UiPlainTextStyle.plain,
                  omitInvalid: true,
                  prosLabel: _labels!.uiBlockPros,
                  consLabel: _labels!.uiBlockCons,
                ),
                defaultSummary: _labels!.markdownDetailsDefaultSummary,
              ),
            ).text
          : safe,
    );
    _entries[message.id] = (
      source: source,
      markdown: renderMarkdown,
      text: text,
    );
    return text;
  }

  List<String> contentsFor(List<Message> messages, AppLocalizations labels) {
    useLabels(labels);
    retain(messages);
    return messages.map(textFor).toList(growable: false);
  }

  /// Keep memory bounded to the screen's current transcript or result set.
  void retain(Iterable<Message> messages) {
    final ids = messages.map((message) => message.id).toSet();
    _entries.removeWhere((id, _) => !ids.contains(id));
  }

  /// Raw database hits with no visible literal match are omitted. Raw offsets
  /// stay out of the new snippet; navigation falls back to the visible query.
  MessageSearchResult? resultFor(
    MessageSearchResult result,
    String query, {
    required bool markdown,
  }) {
    final text = textFor(result.message, markdown: markdown);
    // The database matches tokens ("chat gpt" finds "chat-GPT"), so the words
    // it marked in the source are what the visible text must contain.
    // The whole query wins where it appears; the marked words are the
    // fallback.
    final literal = SearchTextRange.literalMatches(text, query).isNotEmpty;
    final terms = literal ? {query} : _matchedTerms(result, query);
    final ranges = SearchTextRange.sanitizeForText(text, [
      for (final term in terms) ...SearchTextRange.literalMatches(text, term),
    ]);
    if (ranges.isEmpty) return null;
    final first = ranges.first;
    final start = (first.start - 40).clamp(0, text.length);
    final end = (first.end + 80).clamp(0, text.length);
    final prefix = start > 0 ? '…' : '';
    final snippet =
        '$prefix${text.substring(start, end)}'
        '${end < text.length ? '…' : ''}';
    return MessageSearchResult(
      message: result.message,
      conversationId: result.conversationId,
      conversationTitle: result.conversationTitle,
      snippet: SearchSnippet(
        text: snippet,
        ranges: SearchTextRange.sanitizeForText(snippet, [
          for (final term in terms)
            ...SearchTextRange.literalMatches(snippet, term),
        ]),
      ),
    );
  }

  /// The query itself, plus every distinct word the database marked in the
  /// raw snippet.
  static Set<String> _matchedTerms(MessageSearchResult result, String query) {
    final terms = <String>{query.toLowerCase()};
    final raw = result.snippet;
    if (raw != null) {
      for (final range in raw.ranges) {
        if (!range.isValidFor(raw.text)) continue;
        final term = raw.text.substring(range.start, range.end).trim();
        if (term.isNotEmpty) terms.add(term.toLowerCase());
      }
    }
    return terms;
  }
}
