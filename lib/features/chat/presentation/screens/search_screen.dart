// SPDX-License-Identifier: MIT
import '../../../hermes/hermes_conversation_previews.dart';
import '../../../hermes/presentation/widgets/hermes_source_mark.dart';
import '../../../hermes/presentation/widgets/hermes_source_platform.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/layout_class.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/desktop_page_constraint.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/providers/easter_eggs_provider.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../../shared/widgets/open_rail/kit/kbd_badge.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../domain/repositories/message_repository.dart';
import '../../data/providers/chat_utility_providers.dart';
import '../desktop/sidebar_toggle.dart';
import '../providers/chat_providers.dart';
import '../providers/conversation_list_ports.dart';
import '../providers/conversation_activity_providers.dart';
import '../providers/search_message_format_provider.dart';
import '../helpers/search_message_text.dart';
import '../widgets/conversation_agent_badge.dart';
import '../widgets/conversation_icon.dart';
import '../widgets/search_highlighted_text.dart';

class _MoveHighlightIntent extends Intent {
  const _MoveHighlightIntent(this.delta);

  final int delta;
}

class _OpenHighlightIntent extends Intent {
  const _OpenHighlightIntent();
}

class _CloseSearchIntent extends Intent {
  const _CloseSearchIntent();
}

enum _Filter { all, messages, conversations }

/// Global search across conversations and message bodies.
///
/// Top bar with persistent search field → filter pill row with mono
/// hit counts → grouped result rows where matches are highlighted with
/// semantic accent containers and ink.
class SearchScreen extends ConsumerStatefulWidget {
  const SearchScreen({super.key});

  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> {
  final _searchText = SearchMessageTextCache();
  final _searchController = TextEditingController();
  final _resultsScroll = ScrollController();
  final _searchFocus = FocusNode();
  Timer? _debounce;
  Timer? _revealTimer;
  bool _revealOnOpen = true;
  List<GlobalKey> _conversationKeys = [];
  List<GlobalKey> _messageKeys = [];
  String _query = '';
  List<Conversation> _conversationResults = [];
  List<MessageSearchResult> _messageResults = [];
  bool _isLoading = false;
  bool _searchFailed = false;
  int _searchSeq = 0;
  _Filter _filter = _Filter.all;
  int _highlightedIndex = -1;
  bool? _routeWasCurrent;
  String? _searchLocale;

  bool get _canSearch =>
      mounted &&
      (ModalRoute.of(context)?.isCurrent ?? true) &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchChanged);
    _searchFocus.addListener(_onFocusChanged);
  }

  void _onFocusChanged() => setState(() {});

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final current = ModalRoute.of(context)?.isCurrent ?? true;
    final locale = AppLocalizations.of(context)!.localeName;
    final localeChanged = _searchLocale != null && _searchLocale != locale;
    _searchLocale = locale;
    if (localeChanged ||
        (_routeWasCurrent != null && _routeWasCurrent != current)) {
      _retireSearch(loading: current && _query.isNotEmpty);
      if (current && _query.isNotEmpty) _scheduleSearch(_query, Duration.zero);
    }
    _routeWasCurrent = current;
  }

  @override
  void dispose() {
    _searchSeq++;
    _debounce?.cancel();
    _revealTimer?.cancel();
    _searchController.dispose();
    _resultsScroll.dispose();
    _searchFocus.removeListener(_onFocusChanged);
    _searchFocus.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final query = _searchController.text.trim();
    if (query != _query) {
      if (_canSearch &&
          _query.toLowerCase() != 'unbound' &&
          query.toLowerCase() == 'unbound') {
        ref.read(easterEggsProvider.notifier).trigger(EggId.word, context);
      }
      _retireSearch(query: query, loading: query.isNotEmpty && _canSearch);
      if (query.isNotEmpty && _canSearch) {
        _scheduleSearch(query, const Duration(milliseconds: 300));
      }
    }
  }

  void _retireSearch({String? query, bool loading = false}) {
    _debounce?.cancel();
    _revealTimer?.cancel();
    _debounce = null;
    _revealTimer = null;
    _searchSeq++;
    setState(() {
      if (query != null) _query = query;
      _conversationResults = [];
      _messageResults = [];
      _conversationKeys = [];
      _messageKeys = [];
      _highlightedIndex = -1;
      _isLoading = loading;
      _searchFailed = false;
    });
  }

  void _retirePartitionSearch() {
    _searchText.clear();
    _retireSearch(query: '');
    _searchController.clear();
  }

  void _scheduleSearch(String query, Duration delay) {
    final seq = _searchSeq;
    _debounce = Timer(delay, () => _performSearch(query, seq));
  }

  Future<void> _performSearch(String query, int seq) async {
    if (!_canSearch || seq != _searchSeq || query != _query) return;
    final identity = ref.read(localDataIdentityProvider);
    final conversationRepo = ref.read(conversationRepositoryProvider);
    final messageRepo = ref.read(messageRepositoryProvider);
    final loadFormats = ref.read(searchMessageFormatProvider);
    final labels = AppLocalizations.of(context)!;
    bool isCurrent() =>
        _canSearch &&
        seq == _searchSeq &&
        query == _query &&
        ref.read(localDataIdentityProvider) == identity;

    final result =
        await runGuardedAction<
          ({
            List<Conversation> conversations,
            List<MessageSearchResult> messages,
          })?
        >(
          context,
          event: LogEvents.chatSearchDegraded,
          within: InteractionBudgets.storage,
          setBusy: (busy) {
            if (isCurrent()) setState(() => _isLoading = busy);
          },
          silent: true,
          action: () async {
            final conversations = await conversationRepo.searchConversations(
              query,
            );
            if (!isCurrent()) return null;
            final listPort = ref.read(conversationListPortProvider);
            if (listPort is VisibleConversationListPort) {
              final visible = await (listPort as VisibleConversationListPort)
                  .watchVisibleItems()
                  .first;
              if (!isCurrent()) return null;
              final ids = visible
                  .map((item) => item.localConversationId)
                  .toSet();
              conversations.removeWhere(
                (conversation) => !ids.contains(conversation.id),
              );
            }
            final messages = await messageRepo.searchMessages(query);
            if (!isCurrent()) return null;
            final markdownIds = await loadFormats(
              messages.map((result) => result.message).toList(),
            );
            if (!isCurrent()) return null;
            _searchText.useLabels(labels);
            _searchText.retain(messages.map((result) => result.message));
            final rendered = <MessageSearchResult>[
              for (final hit in messages)
                ?_searchText.resultFor(
                  hit,
                  query,
                  markdown: markdownIds.contains(hit.message.id),
                ),
            ];
            return (conversations: conversations, messages: rendered);
          },
        );

    if (!isCurrent()) return;

    if (result == null) {
      setState(() => _searchFailed = true);
      return;
    }

    setState(() {
      _conversationResults = result.conversations;
      _messageResults = result.messages;
      _conversationKeys = List.generate(
        result.conversations.length,
        (_) => GlobalKey(),
      );
      _messageKeys = List.generate(result.messages.length, (_) => GlobalKey());
      _searchFailed = false;
      _highlightedIndex = -1;
    });
    if (_revealTimer == null && _visibleResultCount > 0) {
      _revealTimer = Timer(AppMotion.slow + AppMotion.stagger * 24, () {
        if (mounted) setState(() => _revealOnOpen = false);
      });
    }
  }

  void _rememberQuery() {
    if (!_canSearch) return;
    ref.read(recentSearchQueriesProvider.notifier).remember(_query);
  }

  void _moveHighlight(int delta) {
    if (!_canSearch) return;
    final count = _visibleResultCount;
    if (count == 0) return;
    setState(
      () => _highlightedIndex = (_highlightedIndex + delta).clamp(0, count - 1),
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _highlightedIndex < 0) return;
      final index = _highlightedIndex;
      final key = _filter == _Filter.messages
          ? _messageKeys[index]
          : _filter == _Filter.conversations || index < _conversationKeys.length
          ? _conversationKeys[index]
          : _messageKeys[index - _conversationKeys.length];
      _revealHighlightedResult(key, index, delta.sign);
    });
  }

  void _revealHighlightedResult(GlobalKey key, int index, int direction) {
    if (!mounted || _highlightedIndex != index) return;
    final target = key.currentContext;
    if (target != null) {
      _ensureVisible(target);
      return;
    }
    if (!_resultsScroll.hasClients) return;

    // ListView builds rows lazily, so a distant row has no context. Advance
    // through actual viewports instead of guessing variable row heights.
    final position = _resultsScroll.position;
    final next = (position.pixels + direction * position.viewportDimension)
        .clamp(position.minScrollExtent, position.maxScrollExtent);
    if (next == position.pixels) return;
    _resultsScroll.jumpTo(next);
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _revealHighlightedResult(key, index, direction),
    );
  }

  void _ensureVisible(BuildContext target) {
    Scrollable.ensureVisible(
      target,
      duration: AppMotion.accessible(context, AppMotion.med),
      alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
    );
  }

  int get _visibleResultCount =>
      (_filter == _Filter.messages ? 0 : _conversationResults.length) +
      (_filter == _Filter.conversations ? 0 : _messageResults.length);

  void _openHighlighted() {
    if (!_canSearch || _highlightedIndex < 0) return;
    if (_filter != _Filter.messages &&
        _highlightedIndex < _conversationResults.length) {
      _openConversation(context, _conversationResults[_highlightedIndex].id);
      return;
    }
    final index =
        _highlightedIndex -
        (_filter == _Filter.messages ? 0 : _conversationResults.length);
    if (index >= 0 && index < _messageResults.length) {
      final result = _messageResults[index];
      _openConversation(
        context,
        result.conversationId,
        target: result.toNavigationTarget(_query),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    ref.listen(localDataIdentityProvider, (_, _) => _retirePartitionSearch());
    ref.listen(
      localDataPartitionAccessProvider,
      (_, _) => _retirePartitionSearch(),
    );

    final palette =
        AppLayoutClass.of(context).isSplit &&
        ModalRoute.of(context)?.opaque == false;
    final content = Column(
      mainAxisSize: palette ? MainAxisSize.min : MainAxisSize.max,
      children: [
        _buildTopBar(context, l10n, palette: palette),
        if (palette)
          Divider(height: 1, thickness: 1, color: context.chroma.borderSubtle),
        if (_query.isNotEmpty) _buildFilterRow(),
        Flexible(
          fit: FlexFit.loose,
          child: _buildBody(context, l10n, shrinkWrap: palette),
        ),
        if (palette) _buildPaletteFooter(l10n),
      ],
    );

    if (palette) {
      final size = MediaQuery.sizeOf(context);
      return Material(
        color: Colors.transparent,
        child: Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: EdgeInsets.only(top: size.height * .1),
            child: OpenCornerBox(
              background: context.chroma.surface,
              radius: AppRadius.l,
              child: SizedBox(
                width: size.width < 640 ? size.width - 32 : 640,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: size.height * .7),
                  child: content,
                ),
              ),
            ),
          ),
        ),
      );
    }
    return AppCanvas(
      tone: AppCanvasTone.atmospheric,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: DesktopPageConstraint(maxWidth: 760, child: content),
        ),
      ),
    );
  }

  Widget _buildTopBar(
    BuildContext context,
    AppLocalizations l10n, {
    required bool palette,
  }) {
    final expandSidebar = SidebarExpandScope.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.m,
        AppSpacing.s,
        AppSpacing.m,
        AppSpacing.s,
      ),
      child: Row(
        children: [
          if (expandSidebar != null) ...[
            expandSidebar,
            const SizedBox(width: AppSpacing.s),
          ],
          if (!palette)
            Interactive(
              style: InteractiveStyle.iconGhost,
              onTap: () => Navigator.of(context).pop(),
              semanticLabel: MaterialLocalizations.of(
                context,
              ).backButtonTooltip,
              child: SizedBox(
                width: 40,
                height: 40,
                child: Icon(
                  AppIcons.arrowBack,
                  size: 20,
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
          if (!palette) const SizedBox(width: AppSpacing.s),
          Expanded(child: _buildSearchField(l10n, palette: palette)),
        ],
      ),
    );
  }

  Widget _buildSearchField(AppLocalizations l10n, {required bool palette}) {
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.fast),
      height: palette ? 44 : 40,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: BorderRadius.circular(AppRadius.m),
        border: Border.all(
          color: _searchFocus.hasFocus
              ? context.chroma.accent
              : context.chroma.borderSubtle,
        ),
        boxShadow: _searchFocus.hasFocus
            ? AppElevation.focusRing(context.chroma)
            : null,
      ),
      child: Row(
        children: [
          Icon(AppIcons.search, size: 18, color: context.chroma.accent),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Actions(
              actions: {
                _MoveHighlightIntent: CallbackAction<_MoveHighlightIntent>(
                  onInvoke: (intent) {
                    _moveHighlight(intent.delta);
                    return null;
                  },
                ),
                _OpenHighlightIntent: CallbackAction<_OpenHighlightIntent>(
                  onInvoke: (_) {
                    _openHighlighted();
                    return null;
                  },
                ),
                _CloseSearchIntent: CallbackAction<_CloseSearchIntent>(
                  onInvoke: (_) {
                    unawaited(Navigator.maybePop(context));
                    return null;
                  },
                ),
              },
              child: Shortcuts(
                shortcuts: const {
                  SingleActivator(LogicalKeyboardKey.arrowDown):
                      _MoveHighlightIntent(1),
                  SingleActivator(LogicalKeyboardKey.arrowUp):
                      _MoveHighlightIntent(-1),
                  SingleActivator(LogicalKeyboardKey.enter):
                      _OpenHighlightIntent(),
                  SingleActivator(LogicalKeyboardKey.escape):
                      _CloseSearchIntent(),
                },
                child: TextField(
                  controller: _searchController,
                  onSubmitted: (_) => _rememberQuery(),
                  focusNode: _searchFocus,
                  autofocus: true,
                  cursorColor: context.chroma.accent,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 14,
                    color: context.chroma.textPrimary,
                  ),
                  decoration: InputDecoration(
                    isCollapsed: true,
                    contentPadding: EdgeInsets.zero,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    errorBorder: InputBorder.none,
                    focusedErrorBorder: InputBorder.none,
                    filled: false,
                    hintText: l10n.searchConversationsHint,
                    hintStyle: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 14,
                      color: context.chroma.textDisabled,
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (palette) const KbdBadge('esc'),
          if (_searchController.text.isNotEmpty)
            Interactive(
              style: InteractiveStyle.iconGhost,
              onTap: _searchController.clear,
              semanticLabel: l10n.clear,
              child: Container(
                width: 24,
                height: 24,
                decoration: BoxDecoration(
                  color: context.chroma.surfaceRaised,
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Icon(
                  AppIcons.close,
                  size: 14,
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildFilterRow() {
    final l10n = AppLocalizations.of(context)!;
    final convCount = _conversationResults.length;
    final msgCount = _messageResults.length;
    return Container(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.s,
        AppSpacing.l,
        AppSpacing.s,
      ),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: context.chroma.borderSubtle)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _FilterPill(
              icon: AppIcons.search,
              label: l10n.modelFilterAll,
              count: convCount + msgCount,
              active: _filter == _Filter.all,
              onTap: () => setState(() {
                _filter = _Filter.all;
                _highlightedIndex = -1;
              }),
            ),
            const SizedBox(width: AppSpacing.s),
            _FilterPill(
              icon: AppIcons.formatQuote,
              label: l10n.messages,
              count: msgCount,
              active: _filter == _Filter.messages,
              onTap: () => setState(() {
                _filter = _Filter.messages;
                _highlightedIndex = -1;
              }),
            ),
            const SizedBox(width: AppSpacing.s),
            _FilterPill(
              icon: AppIcons.chatBubbleOutline,
              label: l10n.conversations,
              count: convCount,
              active: _filter == _Filter.conversations,
              onTap: () => setState(() {
                _filter = _Filter.conversations;
                _highlightedIndex = -1;
              }),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPaletteFooter(AppLocalizations l10n) => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
    decoration: BoxDecoration(
      border: Border(top: BorderSide(color: context.chroma.borderSubtle)),
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(
            l10n.searchPaletteKeyboardHint,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
        ),
        if (_query.isNotEmpty)
          Text(
            l10n.results(_visibleResultCount),
            style: AppTypography.tagMono.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
      ],
    ),
  );

  Widget _buildBody(
    BuildContext context,
    AppLocalizations l10n, {
    bool shrinkWrap = false,
  }) {
    if (_isLoading) {
      return Center(
        child: CircularProgressIndicator(color: context.chroma.accent),
      );
    }

    if (_query.isEmpty) {
      return _buildEmptyState(context, l10n, shrinkWrap: shrinkWrap);
    }

    if (_searchFailed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Text(
            l10n.couldNotLoadThisSection,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
        ),
      );
    }

    final showConvs =
        _filter == _Filter.all || _filter == _Filter.conversations;
    final showMessages = _filter == _Filter.all || _filter == _Filter.messages;

    final hasConvs = showConvs && _conversationResults.isNotEmpty;
    final hasMsgs = showMessages && _messageResults.isNotEmpty;

    if (!hasConvs && !hasMsgs) {
      return _buildNoResults(context, l10n);
    }

    return ListView(
      controller: _resultsScroll,
      shrinkWrap: shrinkWrap,
      children: [
        if (hasConvs) ...[
          _SectionHeader(title: l10n.conversations.toUpperCase()),
          for (var i = 0; i < _conversationResults.length; i++)
            StaggeredReveal(
              index: i,
              enabled: _revealOnOpen,
              child: ColoredBox(
                key: _conversationKeys[i],
                color: _highlightedIndex == i
                    ? context.chroma.surfaceRaised
                    : Colors.transparent,
                child: _ConversationResultRow(
                  conversation: _conversationResults[i],
                  query: _query,
                  onTap: () =>
                      _openConversation(context, _conversationResults[i].id),
                ),
              ),
            ),
        ],
        if (hasMsgs) ...[
          _SectionHeader(title: l10n.messages.toUpperCase()),
          for (var i = 0; i < _messageResults.length; i++)
            StaggeredReveal(
              index: i + _conversationResults.length,
              enabled: _revealOnOpen,
              child: ColoredBox(
                key: _messageKeys[i],
                color:
                    _highlightedIndex ==
                        i +
                            (_filter == _Filter.messages
                                ? 0
                                : _conversationResults.length)
                    ? context.chroma.surfaceRaised
                    : Colors.transparent,
                child: _MessageResultRow(
                  result: _messageResults[i],
                  query: _query,
                  onTap: () => _openConversation(
                    context,
                    _messageResults[i].conversationId,
                    target: _messageResults[i].toNavigationTarget(_query),
                  ),
                ),
              ),
            ),
        ],
        const SizedBox(height: AppSpacing.xl),
      ],
    );
  }

  Widget _buildEmptyState(
    BuildContext context,
    AppLocalizations l10n, {
    bool shrinkWrap = false,
  }) {
    final recentQueries = ref.watch(recentSearchQueriesProvider);
    return ListView(
      shrinkWrap: shrinkWrap,
      padding: const EdgeInsets.all(AppSpacing.l),
      children: [
        if (recentQueries.isNotEmpty) ...[
          Text(
            l10n.recent.toUpperCase(),
            style: AppTypography.sectionHeader.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final query in recentQueries)
                PillChip(
                  icon: AppIcons.history,
                  label: query,
                  onTap: () {
                    if (!_canSearch ||
                        !ref
                            .read(recentSearchQueriesProvider)
                            .contains(query)) {
                      return;
                    }
                    _searchController.text = query;
                    _searchController.selection = TextSelection.collapsed(
                      offset: query.length,
                    );
                  },
                ),
            ],
          ),
          const SizedBox(height: 24),
        ] else ...[
          Text(
            l10n.searchEmptyTitle,
            style: AppTypography.sectionHeader.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          const SizedBox(height: 12),
        ],
        Text(
          l10n.searchEmptySubtitle,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textTertiary,
          ),
        ),
      ],
    );
  }

  Widget _buildNoResults(BuildContext context, AppLocalizations l10n) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              AppIcons.searchOff,
              size: 40,
              color: context.chroma.textDisabled,
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.searchNoMatchesFor(_query),
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openConversation(
    BuildContext context,
    int conversationId, {
    SearchNavigationTarget? target,
  }) {
    if (!_canSearch) return;
    _rememberQuery();
    context.pushRoute(
      ChatRoute(
        conversationId,
        searchNavigationTarget:
            target ??
            SearchNavigationTarget(
              conversationId: conversationId,
              query: _query,
            ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;
  const _SectionHeader({required this.title});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        18,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Text(
        title,
        style: AppTypography.mono.copyWith(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: context.chroma.textTertiary,
          letterSpacing: 0.88,
        ),
      ),
    );
  }
}

class _FilterPill extends StatelessWidget {
  final IconData icon;
  final String label;
  final int count;
  final bool active;
  final VoidCallback onTap;

  const _FilterPill({
    required this.icon,
    required this.label,
    required this.count,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.pill,
      active: active,
      onTap: onTap,
      semanticLabel: label,
      semanticSelected: active,
      builder: (context, state, _) {
        final fg = state.isEngaged
            ? context.chroma.accentInk
            : context.chroma.textSecondary;
        return ConstrainedBox(
          constraints: const BoxConstraints(
            minHeight: AppLayout.hitTarget - 2 * AppSpacing.s,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: AppSpacing.xs),
              Text(label, style: AppTypography.note.copyWith(color: fg)),
              if (count > 0) ...[
                const SizedBox(width: AppSpacing.xs),
                Text(
                  '· $count',
                  style: AppTypography.metaMono.copyWith(color: fg),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

class _ConversationResultRow extends ConsumerWidget {
  final Conversation conversation;
  final String query;
  final VoidCallback onTap;

  const _ConversationResultRow({
    required this.conversation,
    required this.query,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activityAt = watchConversationActivityAt(ref, conversation);
    final dateFormat = DateFormat.MMMd(
      Localizations.localeOf(context).toString(),
    );
    final isHermes = conversation.kind == ConversationKind.hermesRelay;
    final source = isHermes
        ? (ref
              .watch(hermesConversationImportedSourcesProvider)
              .value?[conversation.id])
        : null;
    final l10n = AppLocalizations.of(context)!;
    final title = conversation.title.isEmpty
        ? l10n.untitled
        : conversation.title;
    return Interactive(
      style: InteractiveStyle.row,
      onTap: onTap,
      semanticLabel: source == null
          ? title
          : '$title, ${l10n.hermesImportedFrom(HermesSourcePlatform.label(l10n, source))}',
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.s,
        ),
        child: Row(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                ConversationIconTile(raw: conversation.emoji),
                if (source != null)
                  PositionedDirectional(
                    end: -4,
                    bottom: -4,
                    child: HermesSourceMark(platform: source),
                  ),
              ],
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(child: _highlightedTitle(context, title, query)),
                      if (!isHermes && conversation.isAgentic) ...[
                        const SizedBox(width: 6),
                        const ConversationAgentBadge(),
                      ],
                    ],
                  ),
                  _ArchivedLabel(conversationId: conversation.id),
                  if (conversation.isBookmarked) ...[
                    const SizedBox(height: 2),
                    Row(
                      children: [
                        Icon(
                          AppIcons.star,
                          size: 10,
                          color: context.chroma.warning,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          AppLocalizations.of(context)!.pinned,
                          style: TextStyle(
                            fontSize: 11,
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  dateFormat.format(activityAt),
                  style: AppTypography.mono.copyWith(
                    fontSize: 11,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _highlightedTitle(BuildContext context, String text, String query) {
    return SearchHighlightedText(
      text: text,
      ranges: SearchTextRange.literalMatches(text, query),
      maxLines: 1,
      baseStyle: TextStyle(
        fontFamily: AppTypography.fontFamily,
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: context.chroma.textPrimary,
        height: 1.3,
      ),
    );
  }
}

class _MessageResultRow extends StatelessWidget {
  final MessageSearchResult result;
  final String query;
  final VoidCallback onTap;

  const _MessageResultRow({
    required this.result,
    required this.query,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final ts = DateFormat.Hm(
      Localizations.localeOf(context).toString(),
    ).format(result.message.createdAt);
    final snippet = result.snippet!;
    return Interactive(
      style: InteractiveStyle.row,
      onTap: onTap,
      semanticLabel: result.conversationTitle,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(AppSpacing.l, 14, AppSpacing.l, 14),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: context.chroma.surfaceRaised,
                borderRadius: BorderRadius.circular(AppRadius.s),
              ),
              child: Icon(
                AppIcons.formatQuote,
                size: 16,
                color: context.chroma.textSecondary,
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          result.conversationTitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: AppTypography.fontFamily,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: context.chroma.textPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Text(
                        '· $ts',
                        style: AppTypography.mono.copyWith(
                          fontSize: 11,
                          color: context.chroma.textDisabled,
                        ),
                      ),
                    ],
                  ),
                  _ArchivedLabel(conversationId: result.conversationId),
                  const SizedBox(height: 2),
                  SearchHighlightedText(
                    text: snippet.text,
                    ranges: snippet.ranges,
                    maxLines: 2,
                    baseStyle: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 13,
                      color: context.chroma.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Search remains entirely local, including labels from device-local archive.
class _ArchivedLabel extends ConsumerWidget {
  const _ArchivedLabel({required this.conversationId});
  final int conversationId;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final archived =
        ref
            .watch(visibleConversationListViewProvider)
            .value
            ?.any(
              (item) =>
                  item.localConversationId == conversationId && item.archived,
            ) ??
        false;
    return archived
        ? Text(
            AppLocalizations.of(context)!.conversationListArchived,
            style: AppTypography.compactLabel.copyWith(
              color: context.chroma.textSecondary,
            ),
          )
        : const SizedBox.shrink();
  }
}
