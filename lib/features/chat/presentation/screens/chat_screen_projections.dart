// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

// Find owns the full rendered-text index; a normal open only maps row IDs.
extension _HermesChatProjections on _HermesChatScreenState {
  void _ensureProjections(
    List<HermesConversationMessage> source,
    AppLocalizations l10n,
  ) {
    if (identical(_projectionSource, source) &&
        _projectionLocale == l10n.localeName) {
      return;
    }
    _searchText.useLabels(l10n);
    final messages = source
        .map((entry) => entry.message)
        .toList(growable: false);
    final searchableMessages = source
        .where(
          (entry) =>
              entry.message.role != tables.MessageRole.assistant ||
              entry.prompt != null ||
              !isStockHermesHomeNotice(entry.message.content),
        )
        .map((entry) => entry.message)
        .where(
          (message) =>
              !message.isDeleted &&
              (message.role == tables.MessageRole.user ||
                  message.role == tables.MessageRole.assistant),
        )
        .toList(growable: false);
    _projectedMessages = messages;
    _projectedSearchableMessages = searchableMessages;
    _projectedSearchableContents = const [];
    _projectionSource = source;
    _projectionLocale = l10n.localeName;
  }

  List<String> _searchableContents(
    List<HermesConversationMessage> source,
    AppLocalizations l10n,
  ) {
    if (_projectedSearchableContents.isNotEmpty) {
      return _projectedSearchableContents;
    }
    final searchableMessages = _projectedSearchableMessages;
    _searchText.retain(searchableMessages);
    final formats = {
      for (final entry in source) entry.message.id: entry.textFormat,
    };
    _projectedSearchableContents = searchableMessages
        .map(
          (message) => _searchText.textFor(
            message,
            markdown: formats[message.id] == HermesTextFormat.markdown,
            contentOverride: _hermesSearchBody(message),
          ),
        )
        .toList(growable: false);
    return _projectedSearchableContents;
  }
}
