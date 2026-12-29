// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../domain/repositories/message_repository.dart';
import 'search_occurrence.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/utils/haptic_helper.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Search bar for searching within a conversation's messages.
///
/// Shows at the top of the message list, with match count and navigation.
class ConversationSearchBar extends StatefulWidget {
  final List<String> messageContents;
  final void Function(int? matchIndex) onMatchChanged;
  final VoidCallback onClose;
  final ValueChanged<SearchOccurrence?>? onOccurrenceChanged;
  final String initialQuery;
  final int? initialMessageIndex;
  final SearchTextRange? initialRange;

  /// Notifies the parent when the query string itself changes (not just the
  /// match index). The parent threads this into `MessageBubble.highlightQuery`
  /// so matched text gets an inline highlight.
  final ValueChanged<String>? onQueryChanged;

  const ConversationSearchBar({
    super.key,
    required this.messageContents,
    required this.onMatchChanged,
    required this.onClose,
    this.onQueryChanged,
    this.onOccurrenceChanged,
    this.initialQuery = '',
    this.initialMessageIndex,
    this.initialRange,
  });

  @override
  State<ConversationSearchBar> createState() => _ConversationSearchBarState();
}

class _ConversationSearchBarState extends State<ConversationSearchBar> {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  List<SearchOccurrence> _matchIndices = [];
  bool _initialSelectionPending = true;
  int _currentMatchIndex = 0;
  int _matchRevision = 0;

  @override
  void initState() {
    super.initState();
    _controller.text = widget.initialQuery;
    _matchIndices = _matchingIndices(_controller.text.trim());
    _selectInitialMatch();
    _controller.addListener(_onSearchChanged);
    // Focus on open
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.initialQuery.isEmpty) _focusNode.requestFocus();
      if (widget.initialQuery.isNotEmpty) _notifyCurrentMatch();
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant ConversationSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (listEquals(oldWidget.messageContents, widget.messageContents)) return;

    final query = _controller.text.trim().toLowerCase();
    final previousMatchIndex = _currentMatchIndex;
    _matchIndices = _matchingIndices(query);
    _currentMatchIndex = _matchIndices.isEmpty
        ? 0
        : previousMatchIndex < _matchIndices.length
        ? previousMatchIndex
        : _matchIndices.length - 1;

    _selectInitialMatch();
    final revision = ++_matchRevision;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || revision != _matchRevision) return;
      _notifyCurrentMatch();
    });
  }

  List<SearchOccurrence> _matchingIndices(String query) {
    if (query.isEmpty) return const [];
    return [
      for (var i = 0; i < widget.messageContents.length; i++)
        for (final range in SearchTextRange.literalMatches(
          widget.messageContents[i],
          query,
        ))
          SearchOccurrence(
            i,
            RenderedSearchTextRange(start: range.start, end: range.end),
          ),
    ];
  }

  void _selectInitialMatch() {
    if (!_initialSelectionPending || _matchIndices.isEmpty) return;
    final first = _matchIndices.indexWhere(
      (hit) => hit.messageIndex == widget.initialMessageIndex,
    );
    final exact = _matchIndices.indexWhere(
      (hit) =>
          hit.messageIndex == widget.initialMessageIndex &&
          hit.range.start == widget.initialRange?.start,
    );
    if (first >= 0) _currentMatchIndex = exact >= 0 ? exact : first;
    // A route can mount before its older target has loaded.
    if (widget.initialMessageIndex == null ||
        widget.initialMessageIndex! < 0 ||
        first >= 0) {
      _initialSelectionPending = false;
    }
  }

  void _notifyCurrentMatch() {
    final hit = _matchIndices.isEmpty
        ? null
        : _matchIndices[_currentMatchIndex];
    widget.onMatchChanged(hit?.messageIndex);
    widget.onOccurrenceChanged?.call(hit);
  }

  void _onSearchChanged() {
    _matchRevision++;
    _initialSelectionPending = false;
    final raw = _controller.text.trim();
    // Always notify with the un-cased trimmed query so message bubbles can
    // run their case-insensitive highlight pass over the original text.
    widget.onQueryChanged?.call(raw);

    final query = raw.toLowerCase();
    if (query.isEmpty) {
      setState(() {
        _matchIndices = [];
        _currentMatchIndex = 0;
      });
      _notifyCurrentMatch();
      return;
    }

    final matches = _matchingIndices(query);

    setState(() {
      _matchIndices = matches;
      _currentMatchIndex = 0;
    });
    _notifyCurrentMatch();
  }

  void _goToPreviousMatch() {
    if (_matchIndices.isEmpty) return;
    _matchRevision++;
    HapticHelper.selection();
    setState(() {
      _currentMatchIndex =
          (_currentMatchIndex - 1 + _matchIndices.length) %
          _matchIndices.length;
    });
    _notifyCurrentMatch();
  }

  void _goToNextMatch() {
    if (_matchIndices.isEmpty) return;
    _matchRevision++;
    HapticHelper.selection();
    setState(() {
      _currentMatchIndex = (_currentMatchIndex + 1) % _matchIndices.length;
    });
    _notifyCurrentMatch();
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      widget.onClose();
      return KeyEventResult.handled;
    }

    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _goToNextMatch();
      return KeyEventResult.handled;
    }

    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      _goToPreviousMatch();
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    _focusNode.onKeyEvent = _handleKeyEvent;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        border: Border(bottom: BorderSide(color: context.chroma.borderSubtle)),
      ),
      child: Row(
        children: [
          Icon(AppIcons.search, size: 18, color: context.chroma.textTertiary),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _controller,
              focusNode: _focusNode,
              cursorColor: context.chroma.accent,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 14,
                color: context.chroma.textPrimary,
              ),
              decoration: InputDecoration(
                hintText: l10n.searchInConversation,
                hintStyle: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  color: context.chroma.textDisabled,
                ),
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                errorBorder: InputBorder.none,
                focusedErrorBorder: InputBorder.none,
                filled: false,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 6),
              ),
            ),
          ),
          if (_controller.text.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(
              _matchIndices.isEmpty
                  ? l10n.noMatches
                  : l10n.matchCount(
                      _currentMatchIndex + 1,
                      _matchIndices.length,
                    ),
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: _matchIndices.isEmpty
                    ? context.chroma.danger
                    : context.chroma.textTertiary,
              ),
            ),
            if (_matchIndices.isNotEmpty) ...[
              const SizedBox(width: 4),
              IconButton(
                icon: Icon(
                  AppIcons.chevronUp,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                onPressed: _goToPreviousMatch,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(
                  minWidth: AppLayout.hitTarget,
                  minHeight: AppLayout.hitTarget,
                ),
                tooltip: l10n.previousMatch,
              ),
              IconButton(
                icon: Icon(
                  AppIcons.chevronDown,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                onPressed: _goToNextMatch,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(
                  minWidth: AppLayout.hitTarget,
                  minHeight: AppLayout.hitTarget,
                ),
                tooltip: l10n.nextMatch,
              ),
            ],
          ],
          IconButton(
            icon: Icon(
              AppIcons.close,
              size: 18,
              color: context.chroma.textSecondary,
            ),
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: widget.onClose,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(
              minWidth: AppLayout.hitTarget,
              minHeight: AppLayout.hitTarget,
            ),
          ),
        ],
      ),
    );
  }
}

/// Provider for search state in chat screen
class ConversationSearchState {
  final bool isSearching;
  final String query;
  final int? highlightedMessageIndex;

  const ConversationSearchState({
    this.isSearching = false,
    this.query = '',
    this.highlightedMessageIndex,
  });

  ConversationSearchState copyWith({
    bool? isSearching,
    String? query,
    int? highlightedMessageIndex,
    bool clearHighlight = false,
  }) {
    return ConversationSearchState(
      isSearching: isSearching ?? this.isSearching,
      query: query ?? this.query,
      highlightedMessageIndex: clearHighlight
          ? null
          : (highlightedMessageIndex ?? this.highlightedMessageIndex),
    );
  }
}
