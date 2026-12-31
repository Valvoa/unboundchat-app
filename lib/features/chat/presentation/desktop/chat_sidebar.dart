// SPDX-License-Identifier: MIT
import '../../../tasks/presentation/widgets/agent_nav_row.dart';
import '../providers/chat_engine_ports.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/layout_class.dart';
import '../../../../core/config/supabase_providers.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/sync_dot.dart';
import '../../../../shared/widgets/open_rail/kit/kbd_badge.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../core/database/database.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../services/sync/sync_service.dart' show SyncState;
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/logged_detail.dart';
import '../../../../shared/providers/open_source_news_provider.dart';
import '../../../../shared/widgets/open_source_news_card.dart';
import '../../../../shared/widgets/upgrade_nudge_banner.dart';
import '../../../../shared/widgets/sync_locked_banner.dart';
import '../../../settings/presentation/widgets/sync_auth_dialog.dart';
import '../../../settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../../../folders/presentation/providers/folder_provider.dart';
import '../../../projects/presentation/providers/project_providers.dart';
import '../../../tasks/presentation/widgets/tasks_nav_row.dart';
import '../providers/chat_providers.dart';
import '../widgets/conversation_icon.dart';
import '../widgets/conversations_filter.dart';
import '../widgets/agent_chats_filter_widgets.dart';
import '../providers/conversation_family_providers.dart';
import '../providers/conversation_list_ports.dart';
import '../../domain/conversation_families.dart';
import '../../domain/conversation_list_item.dart';
import '../widgets/conversation_family_rows.dart';
import '../widgets/projected_conversation_row.dart';
import 'sidebar_toggle.dart';

/// Filter applied to the desktop sidebar's conversation list.
sealed class SidebarFilter {
  const SidebarFilter();
}

class SidebarAllChats extends SidebarFilter {
  const SidebarAllChats();
}

class SidebarArchived extends SidebarFilter {
  const SidebarArchived();
}

class SidebarFavorites extends SidebarFilter {
  const SidebarFavorites();
}

class SidebarFolderFilter extends SidebarFilter {
  const SidebarFolderFilter(this.folderId);
  final int folderId;

  @override
  bool operator ==(Object other) =>
      other is SidebarFolderFilter && other.folderId == folderId;

  @override
  int get hashCode => folderId.hashCode;
}

class SidebarAgentFilter extends SidebarFilter {
  SidebarAgentFilter(this.gatewayId, this._scope, {String? label})
    : _label = AgentChatsLabel(label);

  final String gatewayId;
  final AgentChatsScope _scope;
  final AgentChatsLabel _label;

  @override
  bool operator ==(Object other) =>
      other is SidebarAgentFilter && other.gatewayId == gatewayId;

  @override
  int get hashCode => gatewayId.hashCode;
}

class SidebarProjectFilter extends SidebarFilter {
  const SidebarProjectFilter(this.projectId);
  final int projectId;

  @override
  bool operator ==(Object other) =>
      other is SidebarProjectFilter && other.projectId == projectId;

  @override
  int get hashCode => projectId.hashCode;
}

/// Persistent left sidebar in the desktop chat shell.
///
/// Hosts: app header, new-chat button, search opener (Cmd+K), filters
/// (All chats / Favorites / [folders]), conversation list, and user footer.
/// All actions are callbacks — the parent shell owns the routing/state.
class ChatSidebar extends ConsumerWidget {
  const ChatSidebar({
    super.key,
    required this.selectedConversationId,
    required this.filter,
    required this.onSelectConversation,
    required this.onNewChat,
    required this.onOpenSearch,
    required this.onOpenSettings,
    required this.onOpenSyncSettings,
    required this.onFilterChanged,
    this.onCollapse,
    this.collapseFocusNode,
    this.revealRows = false,
  });

  final int? selectedConversationId;
  final SidebarFilter filter;
  final ValueChanged<int> onSelectConversation;
  final VoidCallback onNewChat;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenSyncSettings;
  final ValueChanged<SidebarFilter> onFilterChanged;
  final VoidCallback? onCollapse;
  final FocusNode? collapseFocusNode;
  final bool revealRows;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    watchAgentChatsDestination(context, ref);
    final l10n = AppLocalizations.of(context)!;
    final foldersAsync = ref.watch(foldersProvider);
    final projectsAsync = ref.watch(projectsProvider);
    final conversationsAsync = ref.watch(visibleConversationListViewProvider);
    final metadata = ref.watch(conversationsProvider).value ?? <Conversation>[];
    final folders = foldersAsync.value ?? const <Folder>[];
    final projects = projectsAsync.value ?? const <Project>[];
    final now = ref.watch(chatNowProvider);

    return Container(
      decoration: BoxDecoration(
        color: context.chroma.chrome,
        border: BorderDirectional(
          end: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      child: SafeArea(
        left: Directionality.of(context) == TextDirection.ltr,
        right: Directionality.of(context) == TextDirection.rtl,
        child: Column(
          children: [
            _SidebarHeader(
              onCollapse: onCollapse,
              collapseFocusNode: collapseFocusNode,
            ),
            _SidebarNewChatButton(onTap: onNewChat),
            _SidebarSearchField(onTap: onOpenSearch),
            const _SidebarUpgradeNudge(),
            Expanded(
              child: conversationsAsync.when(
                data: (conversations) => _SidebarBody(
                  listReady: !conversationsAsync.isLoading,
                  conversations: metadata,
                  items: conversations,
                  folders: folders,
                  projects: projects,
                  filter: filter,
                  selectedConversationId: selectedConversationId,
                  now: now,
                  revealRows: revealRows,
                  onFilterChanged: onFilterChanged,
                  onSelectConversation: (id) {
                    ref.read(agentChatsRequestProvider.notifier).cancel();
                    onSelectConversation(id);
                  },
                ),
                loading: () => const Center(
                  child: SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
                error: (e, _) {
                  AppLogger.instance.event(
                    LogEvents.uiSectionUnavailable,
                    fields: {
                      'entityKind': LogValue.token('chat_sidebar'),
                      'errorRuntimeType': LogValue.errorType(e),
                      'errorCode': LogValue.errorCode(
                        AppErrorCode.asyncReadFailed,
                      ),
                    },
                    error: e,
                  );
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(AppSpacing.l),
                      child: Text(
                        l10n.errorLoadingConversations,
                        style: TextStyle(color: context.chroma.textSecondary),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  );
                },
              ),
            ),
            _SidebarUserFooter(
              onSettings: onOpenSettings,
              onSyncSettings: onOpenSyncSettings,
            ),
          ],
        ),
      ),
    );
  }
}

// ===================== Header (logo + app name + tier pill) =====================

class _SidebarHeader extends ConsumerWidget {
  const _SidebarHeader({
    required this.onCollapse,
    required this.collapseFocusNode,
  });

  final VoidCallback? onCollapse;
  final FocusNode? collapseFocusNode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isPro = ref.watch(effectiveProProvider);
    final l10n = AppLocalizations.of(context)!;

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 8, 10),
      child: Row(
        children: [
          AnimatedUbLogo(
            dimension: 32,
            intro: true,
            introOnceKey: 'sidebar-header',
            interactive: true,
            semanticLabel: l10n.appTitle,
          ),
          const SizedBox(width: 10),
          Expanded(
            // The app name keeps its full width; the tier pill takes what is
            // left and shrinks rather than cutting the name off.
            child: LayoutBuilder(
              builder: (context, constraints) => Row(
                children: [
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: constraints.maxWidth),
                    child: Text(
                      l10n.appTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.sidebarTitle.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                  // Hidden wherever no subscription is sold; flip
                  // AppConfig.kSubscriptionsEnabled and the pill returns.
                  if (PaywallCopy.showPaidFeatureReminders)
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(start: 4),
                        child: Align(
                          alignment: AlignmentDirectional.centerEnd,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: _SidebarTierPill(isPro: isPro),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (onCollapse != null) ...[
            const SizedBox(width: 6),
            SidebarToggle(
              expanded: true,
              onTap: onCollapse!,
              focusNode: collapseFocusNode,
              compactFace: PlatformUI.isDesktop,
            ),
          ],
        ],
      ),
    );
  }
}

class _SidebarTierPill extends StatelessWidget {
  const _SidebarTierPill({required this.isPro});
  final bool isPro;

  @override
  Widget build(BuildContext context) {
    final bg = isPro
        ? context.chroma.warningContainer
        : context.chroma.surfaceRaised.withValues(alpha: 0.6);
    final fg = isPro ? context.chroma.warning : context.chroma.textTertiary;
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: isPro
            ? null
            : Border.all(color: context.chroma.borderSubtle, width: 1),
      ),
      child: Text(
        isPro ? l10n.tierPillPro : l10n.tierPillFree,
        style: TextStyle(
          color: fg,
          fontFamily: AppTypography.fontFamily,
          fontSize: 10,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.8,
        ),
      ),
    );
  }
}

// ===================== New chat / Search =====================

class _SidebarNewChatButton extends StatelessWidget {
  const _SidebarNewChatButton({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          const iconSize = 18.0;
          const labelStyle = TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 14,
            fontWeight: FontWeight.w600,
          );
          const buttonPadding = EdgeInsets.symmetric(horizontal: AppSpacing.l);
          // The newChat style's default BorderSide also consumes layout space.
          final borderInsets = const Border.fromBorderSide(
            BorderSide(),
          ).dimensions;
          final labelMaxWidth =
              (constraints.maxWidth -
                      borderInsets.horizontal -
                      buttonPadding.horizontal -
                      iconSize -
                      AppSpacing.s)
                  .clamp(0.0, double.infinity);
          final painter = TextPainter(
            text: TextSpan(
              text: l10n.newChat,
              style: DefaultTextStyle.of(context).style.merge(labelStyle),
            ),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            locale: Localizations.localeOf(context),
          )..layout(maxWidth: labelMaxWidth);
          final labelFits = painter.maxIntrinsicWidth <= labelMaxWidth;
          final showShortcut =
              AppLayoutClass.of(context) == AppLayoutClass.desktop &&
              labelFits &&
              labelMaxWidth - painter.maxIntrinsicWidth > AppSpacing.s;
          final contentHeight = painter.height + borderInsets.vertical;
          final height = contentHeight > AppLayout.hitTarget
              ? contentHeight
              : AppLayout.hitTarget;
          painter.dispose();
          final label = Text(l10n.newChat, style: labelStyle);

          return Interactive(
            style: InteractiveStyle.newChat,
            padding: buttonPadding,
            size: Size(double.infinity, height),
            onTap: onTap,
            semanticLabel: l10n.newChat,
            builder: (context, state, _) => Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                AnimatedRotation(
                  duration: AppMotion.accessible(context, AppMotion.med),
                  curve: AppMotion.easeSpring,
                  turns: state.hovered ? 0.25 : 0,
                  child: const Icon(AppIcons.add, size: iconSize),
                ),
                const SizedBox(width: AppSpacing.s),
                if (labelFits) label else Expanded(child: label),
                // The action label owns its width. Only the secondary hint
                // scales down; large text can wrap after the hint disappears.
                if (showShortcut) ...[
                  const SizedBox(width: AppSpacing.s),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: KbdBadge(_shortcutLabel('N')),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

String _shortcutLabel(String key) => PlatformUI.isMacOS ? '⌘$key' : 'Ctrl $key';

class _SidebarSearchField extends StatelessWidget {
  const _SidebarSearchField({required this.onTap});
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
      child: Interactive(
        style: InteractiveStyle.search,
        onTap: onTap,
        semanticLabel: l10n.searchConversations,
        child: Row(
          children: [
            Icon(AppIcons.search, size: 18, color: context.chroma.textTertiary),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                l10n.search,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  color: context.chroma.textTertiary,
                  fontSize: 14,
                ),
              ),
            ),
            if (AppLayoutClass.of(context) == AppLayoutClass.desktop)
              KbdBadge(_shortcutLabel('K')),
          ],
        ),
      ),
    );
  }
}

class _SidebarUpgradeNudge extends ConsumerWidget {
  const _SidebarUpgradeNudge();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final locked = ref.watch(syncUnlockStateProvider).isUnlockRequired;
    if (locked) {
      return SyncLockedBanner(
        onAction: () =>
            unawaited(showSyncUnlockPrompt(context: context, ref: ref)),
      );
    }
    // The news card is in the list below; one card at a time.
    if (ref.watch(openSourceNewsProvider).value !=
        OpenSourceNewsCardState.absent) {
      return const SizedBox.shrink();
    }
    return const UpgradeNudgeBanner(sidebar: true);
  }
}

// ===================== Body (filters + conversation list) =====================

class _SidebarBody extends ConsumerStatefulWidget {
  const _SidebarBody({
    required this.listReady,
    required this.conversations,
    required this.items,
    required this.folders,
    required this.projects,
    required this.filter,
    required this.selectedConversationId,
    required this.now,
    required this.onFilterChanged,
    required this.onSelectConversation,
    required this.revealRows,
  });

  final bool listReady;
  final List<Conversation> conversations;
  final List<ConversationListItem> items;
  final List<Folder> folders;
  final List<Project> projects;
  final SidebarFilter filter;
  final int? selectedConversationId;
  final DateTime now;
  final ValueChanged<SidebarFilter> onFilterChanged;
  final ValueChanged<int> onSelectConversation;
  final bool revealRows;

  @override
  ConsumerState<_SidebarBody> createState() => _SidebarBodyState();
}

class _SidebarBodyState extends ConsumerState<_SidebarBody> {
  final _agentChatsHeader = GlobalKey();

  void _selectFilter(SidebarFilter filter) {
    ref.read(agentChatsRequestProvider.notifier).cancel();
    widget.onFilterChanged(filter);
  }

  void _clearAgentFilter() {
    if (widget.filter is SidebarAgentFilter) {
      widget.onFilterChanged(const SidebarAllChats());
    }
  }

  void _showAgentChats(ChatAgentEngine agent, AgentChatsScope scope) {
    widget.onFilterChanged(
      SidebarAgentFilter(agent.engine.gatewayId, scope, label: agent.label),
    );
    revealAgentChats(_agentChatsHeader, agent.label);
  }

  SidebarFilter _agentFilter(
    List<ChatAgentEngine>? agents,
    AgentChatsScope? scope,
  ) {
    final filter = widget.filter;
    if (filter is! SidebarAgentFilter) return filter;
    final scopeMatches = filter._scope == scope;
    final inCatalog =
        agents == null ||
        agents.any((agent) => agent.engine.gatewayId == filter.gatewayId);
    if (scopeMatches && inCatalog) return filter;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(filter, widget.filter)) _clearAgentFilter();
    });
    return const SidebarAllChats();
  }

  /// The repository already orders the list by last activity; a project
  /// filter also pins favorites, exactly as on the home list.
  List<ConversationListItem> _applyFilter(SidebarFilter filter) {
    final ConversationsFilter shared = switch (filter) {
      SidebarAllChats() => const AllChats(),
      SidebarArchived() => const ArchivedChats(),
      SidebarFavorites() => const Favorites(),
      SidebarAgentFilter(:final gatewayId) => AgentChatsFilter(gatewayId),
      SidebarFolderFilter(folderId: final id) => FolderFilter(id),
      SidebarProjectFilter(projectId: final id) => ProjectFilter(id),
    };
    return shared.applyItems(widget.items, widget.conversations);
  }

  Widget _emptyList(
    BuildContext context,
    AppLocalizations l10n,
    AgentChatsLabel? label,
  ) => SliverToBoxAdapter(
    child: Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        children: [
          Icon(
            AppIcons.chatBubbleOutline,
            size: 28,
            color: context.chroma.textTertiary,
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            label != null
                ? label.emptyTitle(l10n)
                : widget.items.isEmpty
                ? l10n.noConversationsYet
                : l10n.noRecentConversations,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              color: context.chroma.textTertiary,
              fontSize: 12.5,
            ),
            textAlign: TextAlign.center,
          ),
          if (label != null) ...[
            const SizedBox(height: AppSpacing.xs),
            Text(
              l10n.homeEmptyWithAgents,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textTertiary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
    ),
  );

  Widget _listHeader(AppLocalizations l10n, String? agentTitle) =>
      SliverToBoxAdapter(
        child: agentTitle == null
            ? _SidebarSectionHeader(title: l10n.recent)
            : AgentChatsHeader(
                key: _agentChatsHeader,
                title: _SidebarSectionHeader(
                  title: agentTitle,
                  alignment: AlignmentDirectional.centerStart,
                ),
                onClose: () => _selectFilter(const SidebarAllChats()),
              ),
      );

  Widget _chatRows(
    List<ConversationListItem> filtered,
    Map<int, Conversation> byId,
    SidebarFilter activeFilter,
  ) {
    final hasAgentFilter = activeFilter is SidebarAgentFilter;
    final entries = watchConversationListEntries(
      ref,
      filtered,
      grouped: activeFilter is SidebarAllChats,
      selectedId: widget.selectedConversationId,
    );
    return SliverList.builder(
      itemCount: entries.length,
      itemBuilder: (_, i) {
        final row = StaggeredReveal(
          index: i,
          enabled: widget.revealRows,
          child: switch (entries[i]) {
            ConversationListRow(item: final c, :final role) =>
              ProjectedConversationRow(
                item: c,
                dense: true,
                role: role,
                metadata: byId[c.localConversationId],
                selected:
                    c.localConversationId == widget.selectedConversationId,
                now: widget.now,
                onTap: () => widget.onSelectConversation(c.localConversationId),
              ),
            final ConversationListEarlierThreads toggle =>
              ConversationEarlierThreadsRow(entry: toggle, dense: true),
          },
        );
        return !hasAgentFilter
            ? row
            : FocusTraversalOrder(
                order: NumericFocusOrder(2.0 + i),
                child: row,
              );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scope = ref.watch(agentChatsScopeProvider);
    final catalog = ref.watch(chatEngineCatalogProvider);
    final agents = catalog.asData?.value.agents;
    if (widget.listReady) {
      handleAgentChatsRequest(context, ref, _showAgentChats);
    }
    final activeFilter =
        widget.filter is SidebarArchived &&
            !widget.items.any((item) => item.archived)
        ? const SidebarAllChats()
        : _agentFilter(settledAgentChatsCatalog(catalog), scope);
    final activeAgent = switch (activeFilter) {
      SidebarAgentFilter(:final gatewayId) =>
        agents
            ?.where((agent) => agent.engine.gatewayId == gatewayId)
            .firstOrNull,
      _ => null,
    };
    final label = activeFilter is SidebarAgentFilter
        ? activeFilter._label
        : null;
    final filtered = _applyFilter(activeFilter);
    final favoritesCount = const Favorites()
        .applyItems(widget.items, widget.conversations)
        .length;
    final byId = {for (final c in widget.conversations) c.id: c};
    final showNews =
        ref.watch(openSourceNewsProvider).value ==
        OpenSourceNewsCardState.shown;

    return FocusTraversalGroup(
      policy: OrderedTraversalPolicy(),
      child: CustomScrollView(
        slivers: [
          // Scrolls with the list: large text must not push the chats out.
          if (showNews)
            const SliverToBoxAdapter(
              child: OpenSourceNewsCard(
                margin: EdgeInsets.fromLTRB(
                  AppSpacing.m,
                  0,
                  AppSpacing.m,
                  AppSpacing.s,
                ),
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.s,
                vertical: AppSpacing.xs,
              ),
              child: Column(
                children: [
                  _SidebarFilterRow(
                    icon: const Icon(PhosphorIconsRegular.chats, size: 18),
                    label: l10n.allChats,
                    count: visibleConversationItems(widget.items).length,
                    active: activeFilter is SidebarAllChats,
                    onTap: () => _selectFilter(const SidebarAllChats()),
                  ),
                  _SidebarFilterRow(
                    icon: const Icon(PhosphorIconsRegular.star, size: 18),
                    label: l10n.favorites,
                    count: favoritesCount,
                    active: activeFilter is SidebarFavorites,
                    onTap: () => _selectFilter(const SidebarFavorites()),
                  ),
                  if (widget.items.any((item) => item.archived))
                    _SidebarFilterRow(
                      icon: const Icon(AppIcons.history, size: 18),
                      label: l10n.conversationListArchived,
                      count: visibleConversationItems(
                        widget.items,
                        archived: true,
                      ).length,
                      active: activeFilter is SidebarArchived,
                      onTap: () => _selectFilter(const SidebarArchived()),
                    ),
                  for (final folder in widget.folders.where(
                    (folder) => !widget.projects.any(
                      (project) => project.legacyFolderId == folder.id,
                    ),
                  ))
                    _SidebarFilterRow(
                      icon: const Icon(AppIcons.folderOutlined, size: 18),
                      label: folder.name,
                      count: FolderFilter(
                        folder.id,
                      ).applyItems(widget.items, widget.conversations).length,
                      active:
                          activeFilter is SidebarFolderFilter &&
                          activeFilter.folderId == folder.id,
                      onTap: () =>
                          _selectFilter(SidebarFolderFilter(folder.id)),
                    ),
                  const TasksNavRow(),
                  if (agents != null && agents.isNotEmpty) ...[
                    _InlineSectionHeader(title: l10n.hermesAgents),
                    for (final agent in agents)
                      AgentNavRow(
                        agent: agent,
                        active: agent == activeAgent,
                        focusRequest: activeFilter is SidebarAgentFilter
                            ? activeFilter
                            : null,
                        chatCount: AgentChatsFilter(
                          agent.engine.gatewayId,
                        ).applyItems(widget.items, widget.conversations).length,
                      ),
                  ],
                  ...[
                    _InlineSectionHeader(title: l10n.projects),
                    for (final project in widget.projects)
                      _SidebarProjectRow(
                        project: project,
                        active:
                            activeFilter is SidebarProjectFilter &&
                            activeFilter.projectId == project.id,
                        onTap: () =>
                            _selectFilter(SidebarProjectFilter(project.id)),
                      ),
                    _SidebarFilterRow(
                      key: const ValueKey('runtimeProjects.navRow'),
                      icon: const Icon(AppIcons.folderOpenOutlined, size: 18),
                      label: l10n.runtimeProjectsAll,
                      count: widget.projects.length,
                      active: false,
                      onTap: () =>
                          context.pushRoute<void>(const ProjectsRoute()),
                    ),
                  ],
                ],
              ),
            ),
          ),
          _listHeader(l10n, label?.title(l10n, activeAgent, catalog)),
          if (filtered.isEmpty)
            _emptyList(context, l10n, label)
          else
            _chatRows(filtered, byId, activeFilter),
          const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.s)),
        ],
      ),
    );
  }
}

class _SidebarSectionHeader extends StatelessWidget {
  const _SidebarSectionHeader({
    required this.title,
    this.alignment = Alignment.centerLeft,
  });
  final String title;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 16, 6),
      child: Align(
        alignment: alignment,
        child: Text(
          title.toUpperCase(),
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: context.chroma.textTertiary,
            letterSpacing: 0.88,
          ),
        ),
      ),
    );
  }
}

class _InlineSectionHeader extends StatelessWidget {
  const _InlineSectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 14, 8, 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Semantics(
          header: true,
          child: Text(
            title.toUpperCase(),
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 10,
              fontWeight: FontWeight.w700,
              color: context.chroma.textDisabled,
              letterSpacing: 0.8,
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarFilterRow extends StatelessWidget {
  const _SidebarFilterRow({
    super.key,
    required this.icon,
    required this.label,
    required this.count,
    required this.active,
    required this.onTap,
  });

  final Widget icon;
  final String label;
  final int count;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.filter,
      active: active,
      semanticSelected: active,
      onTap: onTap,
      semanticLabel: label,
      child: Row(
        children: [
          IconTheme(
            data: IconThemeData(
              size: 18,
              color: active
                  ? context.chroma.accent
                  : context.chroma.textPrimary.withValues(alpha: 0.9),
            ),
            child: icon,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Text(
            count.toString(),
            style: TextStyle(
              fontFamily: AppTypography.metaMono.fontFamily,
              fontSize: 11,
              color: active
                  ? context.chroma.accent
                  : context.chroma.textDisabled,
            ),
          ),
        ],
      ),
    );
  }
}

class _SidebarProjectRow extends ConsumerWidget {
  const _SidebarProjectRow({
    required this.project,
    required this.active,
    required this.onTap,
  });

  final Project project;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final countAsync = ref.watch(projectConversationCountProvider(project.id));
    return Interactive(
      style: InteractiveStyle.filter,
      active: active,
      semanticSelected: active,
      onTap: onTap,
      semanticLabel: project.name,
      child: Row(
        children: [
          folderIconWidget(
            project.icon,
            size: 18,
            color: active
                ? context.chroma.accent
                : context.chroma.textPrimary.withValues(alpha: 0.9),
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              project.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          countAsync.view(
            data: (count) => Text(
              count.toString(),
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11,
                color: active
                    ? context.chroma.accent
                    : context.chroma.textDisabled,
              ),
            ),
            loading: () => Text(
              '...',
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11,
                color: active
                    ? context.chroma.accent
                    : context.chroma.textDisabled,
              ),
            ),
            event: LogEvents.uiSectionUnavailable,
            fields: {'section': LogValue.token('sidebar_project_count')},
            invisibleBecause: 'badge_sized_count_list_reports_its_own_failure',
          ),
        ],
      ),
    );
  }
}

// ===================== User footer =====================

class _SidebarUserFooter extends ConsumerWidget {
  const _SidebarUserFooter({
    required this.onSettings,
    required this.onSyncSettings,
  });

  final VoidCallback onSettings;
  final VoidCallback onSyncSettings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final user = ref.watch(currentUserProvider);
    final signedIn = user != null;

    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          Expanded(
            child: signedIn
                ? _SidebarSignedInBlock(user: user)
                : _SidebarSignedOutBlock(label: l10n.signIn),
          ),
          const SizedBox(width: 6),
          _SidebarSyncDot(onTap: onSyncSettings),
          const SizedBox(width: 2),
          Interactive(
            key: const ValueKey(ScenarioKeys.settingsSidebarButton),
            style: InteractiveStyle.iconGhost,
            onTap: onSettings,
            semanticLabel: l10n.settings,
            child: const Icon(AppIcons.settingsOutlined, size: 18),
          ),
        ],
      ),
    );
  }
}

class _SidebarSignedInBlock extends StatelessWidget {
  const _SidebarSignedInBlock({required this.user});
  final User user;

  @override
  Widget build(BuildContext context) {
    final email = user.email ?? '';
    final metaName =
        (user.userMetadata?['full_name'] ??
                user.userMetadata?['name'] ??
                user.userMetadata?['displayName'])
            as String?;
    final displayName = (metaName != null && metaName.trim().isNotEmpty)
        ? metaName.trim()
        : (email.isNotEmpty
              ? email.split('@').first
              : AppLocalizations.of(context)!.anonymousAccount);
    final initial = displayName.isNotEmpty
        ? displayName.characters.first.toUpperCase()
        : 'U';

    return Row(
      children: [
        Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: context.chroma.accentContainer,
            shape: BoxShape.circle,
            border: Border.all(color: context.chroma.accentBorder),
          ),
          alignment: Alignment.center,
          child: Text(
            initial,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              color: context.chroma.accentInk,
              fontWeight: FontWeight.w700,
              fontSize: 13,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  color: context.chroma.textPrimary,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  height: 1.2,
                ),
              ),
              if (email.isNotEmpty)
                Text(
                  email,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    color: context.chroma.textDisabled,
                    fontSize: 10.5,
                    height: 1.3,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _SidebarSignedOutBlock extends StatelessWidget {
  const _SidebarSignedOutBlock({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => SyncAuthDialog.show(context),
          child: Row(
            children: [
              Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: context.chroma.accentContainer,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: context.chroma.accentBorder,
                    width: 1,
                  ),
                ),
                alignment: Alignment.center,
                child: Icon(
                  AppIcons.login,
                  size: 14,
                  color: context.chroma.accent,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                // The Semantics above already carries the label; without
                // this a screen reader announces it twice.
                child: ExcludeSemantics(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      color: context.chroma.textPrimary,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SidebarSyncDot extends ConsumerStatefulWidget {
  const _SidebarSyncDot({required this.onTap});
  final VoidCallback onTap;

  @override
  ConsumerState<_SidebarSyncDot> createState() => _SidebarSyncDotState();
}

class _SidebarSyncDotState extends ConsumerState<_SidebarSyncDot> {
  SyncUnlockState _unlockState = const SyncUnlockState.unverified();

  @override
  void initState() {
    super.initState();
    ref.listenManual(
      syncUnlockStateProvider,
      (previous, next) {
        if (next == _unlockState) return;
        if (previous == null) {
          _unlockState = next;
        } else if (mounted) {
          setState(() => _unlockState = next);
        }
      },
      // A dependency failure is not evidence that sync is disabled or locked.
      onError: (error, stackTrace) {
        if (_unlockState == const SyncUnlockState.unverified()) return;
        if (mounted) {
          setState(() => _unlockState = const SyncUnlockState.unverified());
        }
      },
      fireImmediately: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final engineBusy = ref.watch(isSyncInProgressProvider);
    final statusAsync = ref.watch(syncStatusProvider);
    final unlockState = _unlockState;
    final isReady = unlockState.isReady;

    Color color;
    String tooltip;
    if (unlockState.isUnlockRequired) {
      color = context.chroma.warning;
      tooltip = l10n.syncLocked;
    } else if (!isReady) {
      color = context.chroma.textDisabled;
      tooltip = switch (unlockState.status) {
        SyncUnlockStatus.resolving ||
        SyncUnlockStatus.unverified => l10n.syncConfiguring,
        SyncUnlockStatus.notApplicable
            when unlockState.notApplicableReason ==
                SyncUnlockNotApplicableReason.notAuthenticated =>
          l10n.syncNotConfigured,
        SyncUnlockStatus.setupRequired => l10n.encryptionNotConfigured,
        _ => l10n.syncDisabled,
      };
    } else {
      final status = statusAsync.value;
      final state = engineBusy ? SyncState.syncing : status?.state;
      switch (state) {
        case SyncState.syncing:
          color = context.chroma.warning;
          tooltip = l10n.syncing;
          break;
        case SyncState.error:
          final quarantineOnly = status?.isQuarantineOnly ?? false;
          color = quarantineOnly
              ? context.chroma.warning
              : context.chroma.danger;
          tooltip = quarantineOnly ? l10n.syncQuarantinedItems : l10n.syncError;
          break;
        case SyncState.offline:
        case SyncState.disabled:
          color = context.chroma.textDisabled;
          tooltip = state == SyncState.offline
              ? l10n.syncOffline
              : l10n.syncDisabled;
          break;
        case SyncState.idle:
        case null:
          color = context.chroma.success;
          tooltip = l10n.allSynced;
      }
    }

    final dot = Tooltip(
      message: tooltip,
      child: Interactive(
        style: InteractiveStyle.iconGhost,
        onTap: widget.onTap,
        semanticLabel: tooltip,
        size: const Size.square(44),
        child: Center(
          child: SyncDot(color: color, pulsing: engineBusy),
        ),
      ),
    );
    final technicalError =
        statusAsync.value?.state == SyncState.error &&
            !(statusAsync.value?.isQuarantineOnly ?? false)
        ? statusAsync.value?.errorMessage
        : null;
    return technicalError != null && technicalError.isNotEmpty
        ? LoggedDetail(
            detail: technicalError,
            event: LogEvents.syncSidebarStatusReportedFailed,
            child: dot,
          )
        : dot;
  }
}
