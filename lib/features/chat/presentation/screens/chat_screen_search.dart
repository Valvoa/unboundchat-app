// SPDX-License-Identifier: MIT
part of 'chat_screen.dart';

extension _ChatSearch on _ChatScreenState {
  SearchTextRange? get _initialSearchRange {
    final target = widget.searchNavigationTarget;
    final message = _currentMessages
        ?.where((row) => row.id == target?.messageId)
        .firstOrNull;
    if (message == null || target?.contentRange == null) return null;
    if (target!.contentRange is RenderedSearchTextRange) {
      return target.contentRange;
    }
    return SearchDisplayText.mapRange(
      message.content,
      _searchText.textFor(message),
      target.contentRange,
    );
  }

  void _toggleSearch() {
    _updateSearchState(() {
      _isSearching = !_isSearching;
      _searchTranscriptExpanded |= _isSearching;
      // Closing the bar should also drop the active highlight so the chat
      // returns to its normal rendering instead of leaving stale matches.
      if (!_isSearching) {
        _highlightQuery = null;
        _searchNavigationTarget = null;
        _scroll.cancelMessageAnchor();
      }
    });
  }

  void _closeSearch() {
    _updateSearchState(() {
      _isSearching = false;
      _highlightQuery = null;
      _searchNavigationTarget = null;
      _scroll.cancelMessageAnchor();
    });
  }

  void _onSearchMatchChanged(SearchOccurrence? occurrence) {
    final messages = _currentMessages;
    if (occurrence == null || messages == null) {
      _updateSearchState(() => _searchNavigationTarget = null);
      return;
    }
    final message = messages[occurrence.messageIndex];
    _updateSearchState(() {
      _searchNavigationTarget = SearchNavigationTarget(
        conversationId: _conversationId!,
        messageId: message.id,
        query: _highlightQuery ?? '',
        contentRange: occurrence.range,
      );
    });
    _scroll.requestMessage(message.id);
  }
}

extension _HermesSearch on _HermesChatScreenState {
  String _hermesSearchBody(Message message) {
    if (message.role != tables.MessageRole.assistant) return message.content;
    final body =
        parseHermesCronDelivery(message.content)?.body ?? message.content;
    return parseHermesMessageButtons(body)?.body ?? body;
  }

  SearchTextRange? _initialHermesSearchRange(
    List<Message> messages,
    List<String> contents,
  ) {
    final target = widget.searchNavigationTarget;
    final index = messages.indexWhere((row) => row.id == target?.messageId);
    if (index < 0 || target?.contentRange == null) return null;
    if (target!.contentRange is RenderedSearchTextRange) {
      return target.contentRange;
    }
    return SearchDisplayText.mapRange(
      messages[index].content,
      contents[index],
      target.contentRange,
    );
  }
}
