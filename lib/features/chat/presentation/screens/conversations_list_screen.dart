// SPDX-License-Identifier: MIT
import '../../../tasks/presentation/widgets/agent_nav_row.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/performance/ui_work_context.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/shortcuts/keyboard_shortcuts.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/free_tier/free_tier_providers.dart';
import '../../../../shared/providers/easter_eggs_provider.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_canvas.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/retained_route_semantics.dart';
import '../../../../shared/providers/open_source_news_provider.dart';
import '../../../../shared/widgets/open_source_news_card.dart';
import '../../../../shared/widgets/upgrade_nudge_banner.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../shared/widgets/sync_locked_banner.dart';
import '../../../byoc/data/agent_setup_policy.dart';
import '../../../folders/presentation/providers/folder_provider.dart';
import '../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../projects/presentation/providers/project_providers.dart';
import '../../../settings/presentation/screens/sync_settings_screen.dart';
import '../../../tasks/presentation/widgets/tasks_nav_row.dart';
import '../../../settings/presentation/widgets/sync_unlock_prompt_host.dart';
import '../providers/chat_providers.dart';
import '../widgets/api_key_required_sheet.dart';
import '../widgets/agent_chats_filter_widgets.dart';
import '../../domain/conversation_families.dart';
import '../../domain/conversation_list_item.dart';
import '../providers/conversation_family_providers.dart';
import '../providers/conversation_list_ports.dart';
import '../providers/chat_engine_ports.dart';
import '../widgets/conversation_family_rows.dart';
import '../widgets/projected_conversation_row.dart';
import '../widgets/conversations_filter.dart';
import '../widgets/conversations_filter_row.dart';
import '../widgets/conversations_page_head.dart';
import '../widgets/conversations_user_footer.dart';

class ConversationsListScreen extends ConsumerStatefulWidget {
  const ConversationsListScreen({super.key});

  @override
  ConsumerState<ConversationsListScreen> createState() =>
      _ConversationsListScreenState();
}

class _ConversationsListScreenState
    extends ConsumerState<ConversationsListScreen> {
  ConversationsFilter _filter = const AllChats();
  final _agentChatsHeader = GlobalKey();
  AgentChatsLabel? _agentChatsLabel;
  final _rowWidgets =
      <
        int,
        ({
          ConversationListItem item,
          Conversation? metadata,
          ConversationFamilyRole role,
          Widget child,
        })
      >{};
  bool _showStagger = false;
  Timer? _staggerTimer;
  final ScrollController _listScroll = ScrollController();
  final EggPullTracker _pull = EggPullTracker();
  final ValueNotifier<double> _pullDistance = ValueNotifier(0);
  bool _pullReleasing = false;
  bool _resumeProjectionPending = false;
  late final AppLifecycleListener _projectionLifecycle;

  @override
  void initState() {
    super.initState();
    _projectionLifecycle = AppLifecycleListener(
      onResume: () {
        _resumeProjectionPending = true;
      },
    );
    _showStagger = FirstViewOnce('conversation-list').claim();
    if (_showStagger) {
      _staggerTimer = Timer(AppMotion.stagger * 24 + AppMotion.slow, () {
        if (mounted) setState(() => _showStagger = false);
      });
    }
  }

  @override
  void dispose() {
    _projectionLifecycle.dispose();
    _staggerTimer?.cancel();
    _listScroll.dispose();
    _pullDistance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    watchAgentChatsDestination(context, ref);
    ref.listen(agentChatsScopeProvider, (_, _) => _resetAgentFilter());
    ref.listen(chatEngineCatalogProvider, (_, next) {
      final agents = settledAgentChatsCatalog(next);
      if (_filter case AgentChatsFilter(:final gatewayId)
          when agents != null &&
              !agents.any((agent) => agent.engine.gatewayId == gatewayId)) {
        _resetAgentFilter();
      }
    });
    final foldersAsync = ref.watch(foldersProvider);
    final projectsAsync = ref.watch(projectsProvider);
    final conversationsAsync = ref.watch(visibleConversationListViewProvider);
    if (!conversationsAsync.isLoading && conversationsAsync.asData != null) {
      handleAgentChatsRequest(context, ref, _showAgentChats);
    }
    final metadata = ref.watch(conversationsProvider).value ?? <Conversation>[];
    final l10n = AppLocalizations.of(context)!;

    // Home stays mounted under every chat, sheet and settings route, which is
    // when app banners, the offline strip and sync banners move its content.
    return RetainedRouteSemantics(
      child: AppShortcutsWrapper(
        onNewConversation: () => _openNewChat(context),
        onOpenSettings: () => _openSettings(context),
        onOpenSearch: () => _openSearch(context),
        child: Scaffold(
          backgroundColor: context.chroma.canvas,
          body: AppCanvas(
            tone: AppCanvasTone.atmospheric,
            child: SafeArea(
              bottom: false,
              child: Column(
                children: [
                  const ConversationsPageHead(),
                  _NewChatButton(onTap: () => _openNewChat(context)),
                  _SearchField(onTap: () => _openSearch(context)),
                  Expanded(
                    child: Column(
                      // Tight viewport constraints let Flutter 3.44.5 invalidate
                      // the scroll semantics' own geometry after a banner moves
                      // this retained route while it is offstage.
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        ValueListenableBuilder<double>(
                          valueListenable: _pullDistance,
                          builder: (context, pull, _) =>
                              TweenAnimationBuilder<double>(
                                tween: Tween(
                                  end: AppMotion.reduce(context) ? 0 : pull,
                                ),
                                duration: _pullReleasing
                                    ? AppMotion.slow
                                    : AppMotion.instant,
                                curve: AppMotion.easeSpring,
                                builder: (context, visiblePull, _) => SizedBox(
                                  key: const ValueKey('conversation-pull-gap'),
                                  height: (visiblePull * .5).clamp(0, 120),
                                  child: Center(
                                    child: visiblePull <= 0
                                        ? const SizedBox.shrink()
                                        : AnimatedUbLogo(
                                            dimension: (visiblePull * .4).clamp(
                                              0,
                                              40,
                                            ),
                                            alive: true,
                                          ),
                                  ),
                                ),
                              ),
                        ),
                        Expanded(
                          child: conversationsAsync.when(
                            data: (conversations) {
                              final folders = foldersAsync.value ?? [];
                              final projects = projectsAsync.value ?? [];
                              return _buildBody(
                                context,
                                ref,
                                folders,
                                projects,
                                conversations,
                                metadata,
                                l10n,
                              );
                            },
                            loading: () => const Center(
                              child: CircularProgressIndicator(),
                            ),
                            error: (e, _) => Center(
                              child: Padding(
                                padding: const EdgeInsets.all(AppSpacing.l),
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(
                                      AppIcons.errorOutline,
                                      size: 32,
                                      color: context.chroma.textTertiary,
                                    ),
                                    const SizedBox(height: AppSpacing.s),
                                    Text(
                                      l10n.errorLoadingConversations,
                                      style: TextStyle(
                                        color: context.chroma.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  ConversationsUserFooter(
                    onSettings: () => _openSettings(context),
                    onSyncSettings: () => _openSyncSettings(context),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showAgentChats(ChatAgentEngine agent, AgentChatsScope _) {
    setState(() {
      _filter = AgentChatsFilter(agent.engine.gatewayId);
      _agentChatsLabel = AgentChatsLabel(agent.label);
    });
    revealAgentChats(_agentChatsHeader, agent.label);
  }

  void _resetAgentFilter() {
    if (_filter is AgentChatsFilter) _setFilter(const AllChats());
  }

  void _selectFilter(ConversationsFilter filter) {
    ref.read(agentChatsRequestProvider.notifier).cancel();
    _setFilter(filter);
  }

  void _setFilter(ConversationsFilter filter) {
    _agentChatsLabel = null;
    setState(() => _filter = filter);
  }

  Widget _listHeader(
    AppLocalizations l10n,
    ChatAgentEngine? agent,
    AsyncValue<ChatEngineCatalog> catalog,
  ) => SliverToBoxAdapter(
    child: _filter is! AgentChatsFilter
        ? _SectionHeader(title: l10n.recent)
        : AgentChatsHeader(
            key: _agentChatsHeader,
            title: _SectionHeader(
              title:
                  _agentChatsLabel?.title(l10n, agent, catalog) ??
                  l10n.agentChatsRowTitle,
            ),
            onClose: () => _selectFilter(const AllChats()),
          ),
  );

  Widget _emptyList(
    BuildContext context,
    AppLocalizations l10n,
    List<ConversationListItem> conversations,
    List<ChatAgentEngine>? agents,
  ) => SliverFillRemaining(
    hasScrollBody: false,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              AppIcons.chatBubbleOutline,
              size: 32,
              color: context.chroma.textTertiary,
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              _filter is AgentChatsFilter
                  ? _agentChatsLabel!.emptyTitle(l10n)
                  : conversations.isEmpty
                  ? l10n.noConversationsYet
                  : l10n.noRecentConversations,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                color: context.chroma.textSecondary,
                fontSize: 14,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              _filter is AgentChatsFilter || (agents?.isNotEmpty ?? false)
                  ? l10n.homeEmptyWithAgents
                  : l10n.startNewChatToBegin,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                color: context.chroma.textTertiary,
                fontSize: 13,
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _buildBody(
    BuildContext context,
    WidgetRef ref,
    List<Folder> folders,
    List<Project> projects,
    List<ConversationListItem> conversations,
    List<Conversation> metadata,
    AppLocalizations l10n,
  ) {
    final catalog = ref.watch(chatEngineCatalogProvider);
    final agents = catalog.asData?.value.agents;
    final activeAgent = switch (_filter) {
      AgentChatsFilter(:final gatewayId) =>
        agents
            ?.where((agent) => agent.engine.gatewayId == gatewayId)
            .firstOrNull,
      _ => null,
    };
    final kind = _resumeProjectionPending
        ? UiWorkKind.homeResumeProjection
        : UiWorkKind.homeListProjection;
    _resumeProjectionPending = false;
    final projection = UiWorkContext.measure(kind, () {
      final filter =
          _filter is ArchivedChats &&
              !conversations.any((item) => item.archived)
          ? const AllChats()
          : _filter;
      final filtered = filter.applyItems(conversations, metadata);
      final byId = {for (final c in metadata) c.id: c};
      final favoritesCount = const Favorites()
          .applyItems(conversations, metadata)
          .length;
      return (
        filter: filter,
        filtered: filtered,
        byId: byId,
        favoritesCount: favoritesCount,
      );
    }, rowCount: conversations.length);
    final (:filter, :filtered, :byId, :favoritesCount) = projection;
    final entries = watchConversationListEntries(
      ref,
      filtered,
      grouped: filter is AllChats,
    );
    final currentIds = conversations
        .map((item) => item.localConversationId)
        .toSet();
    _rowWidgets.removeWhere((id, _) => !currentIds.contains(id));
    final syncLocked = ref.watch(syncUnlockStateProvider).isUnlockRequired;
    final news = ref.watch(openSourceNewsProvider).value;

    return Listener(
      onPointerSignal: (event) {
        if (event is! PointerScrollEvent || event.scrollDelta.dy >= 0) return;
        if (!_listScroll.hasClients ||
            _listScroll.position.pixels >
                _listScroll.position.minScrollExtent) {
          return;
        }
        if (_pull.wheelScroll(
          event.scrollDelta.dy,
          ref.read(eggClockProvider)(),
        )) {
          ref.read(easterEggsProvider.notifier).trigger(EggId.pull, context);
        }
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification.depth != 0 ||
              notification.metrics.axis != Axis.vertical) {
            return false;
          }
          if (notification is OverscrollNotification) {
            if (notification.overscroll < 0) {
              _pullReleasing = false;
              _pullDistance.value -= notification.overscroll;
            }
            if (_pull.touchOverscroll(notification.overscroll)) {
              ref
                  .read(easterEggsProvider.notifier)
                  .trigger(EggId.pull, context);
            }
          } else if (notification is ScrollUpdateNotification &&
              notification.dragDetails != null &&
              notification.metrics.pixels <
                  notification.metrics.minScrollExtent) {
            final distance =
                notification.metrics.minScrollExtent -
                notification.metrics.pixels;
            final added = distance - _pullDistance.value;
            _pullReleasing = false;
            _pullDistance.value = distance;
            if (added > 0 && _pull.touchOverscroll(-added)) {
              ref
                  .read(easterEggsProvider.notifier)
                  .trigger(EggId.pull, context);
            }
          } else if (notification is ScrollEndNotification) {
            _pull.touchEnded();
            _pullReleasing = true;
            _pullDistance.value = 0;
          }
          return false;
        },
        child: CustomScrollView(
          controller: _listScroll,
          slivers: [
            SliverToBoxAdapter(
              child: syncLocked
                  ? SyncLockedBanner(
                      onAction: () => unawaited(
                        showSyncUnlockPrompt(context: context, ref: ref),
                      ),
                    )
                  : news == OpenSourceNewsCardState.shown
                  ? const OpenSourceNewsCard(
                      margin: EdgeInsets.fromLTRB(
                        AppSpacing.l,
                        AppSpacing.s,
                        AppSpacing.l,
                        AppSpacing.xs,
                      ),
                    )
                  : news == OpenSourceNewsCardState.absent
                  ? const UpgradeNudgeBanner()
                  : const SizedBox.shrink(),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.s,
                  vertical: AppSpacing.xs,
                ),
                child: Column(
                  children: [
                    FilterRow(
                      icon: const Icon(PhosphorIconsRegular.chats, size: 18),
                      label: l10n.allChats,
                      count: visibleConversationItems(conversations).length,
                      active: filter is AllChats,
                      onTap: () => _selectFilter(const AllChats()),
                    ),
                    FilterRow(
                      icon: const Icon(PhosphorIconsRegular.star, size: 18),
                      label: l10n.favorites,
                      count: favoritesCount,
                      active: filter is Favorites,
                      onTap: () => _selectFilter(const Favorites()),
                    ),
                    if (conversations.any((item) => item.archived))
                      FilterRow(
                        icon: const Icon(AppIcons.history, size: 18),
                        label: l10n.conversationListArchived,
                        count: visibleConversationItems(
                          conversations,
                          archived: true,
                        ).length,
                        active: filter is ArchivedChats,
                        onTap: () => _selectFilter(const ArchivedChats()),
                      ),
                    for (final folder in folders.where(
                      (folder) => !projects.any(
                        (project) => project.legacyFolderId == folder.id,
                      ),
                    ))
                      FolderFilterRow(
                        folder: folder,
                        count: FolderFilter(
                          folder.id,
                        ).applyItems(conversations, metadata).length,
                        active: filter == FolderFilter(folder.id),
                        onTap: () => _selectFilter(FolderFilter(folder.id)),
                      ),
                    const TasksNavRow(),
                    if (agents != null && agents.isNotEmpty) ...[
                      _InlineSectionHeader(title: l10n.hermesAgents),
                      for (final agent in agents)
                        AgentNavRow(
                          agent: agent,
                          active: agent == activeAgent,
                          chatCount: AgentChatsFilter(
                            agent.engine.gatewayId,
                          ).applyItems(conversations, metadata).length,
                        ),
                    ],
                    _InlineSectionHeader(title: l10n.projects),
                    for (final project in projects)
                      ProjectFilterRow(
                        project: project,
                        active:
                            _filter is ProjectFilter &&
                            (_filter as ProjectFilter).projectId == project.id,
                        onTap: () => _selectFilter(ProjectFilter(project.id)),
                      ),
                    FilterRow(
                      key: const ValueKey('runtimeProjects.navRow'),
                      icon: const Icon(AppIcons.folderOpenOutlined, size: 18),
                      label: l10n.runtimeProjectsAll,
                      count: projects.length,
                      active: false,
                      onTap: () =>
                          context.pushRoute<void>(const ProjectsRoute()),
                    ),
                  ],
                ),
              ),
            ),
            _listHeader(l10n, activeAgent, catalog),
            if (filtered.isEmpty)
              _emptyList(context, l10n, conversations, agents)
            else
              SliverList.builder(
                itemCount: entries.length,
                itemBuilder: (_, i) => StaggeredReveal(
                  index: i,
                  enabled: _showStagger,
                  child: switch (entries[i]) {
                    ConversationListRow(:final item, :final role) => _rowWidget(
                      item,
                      byId[item.localConversationId],
                      role,
                    ),
                    final ConversationListEarlierThreads toggle =>
                      ConversationEarlierThreadsRow(entry: toggle),
                  },
                ),
              ),
            const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.s)),
          ],
        ),
      ),
    );
  }

  Widget _rowWidget(
    ConversationListItem item,
    Conversation? metadata,
    ConversationFamilyRole role,
  ) {
    final id = item.localConversationId;
    final old = _rowWidgets[id];
    // The role carries depth, the parent title and the date-title decision,
    // so a parent rename refreshes its thread rows.
    if (old != null &&
        old.item == item &&
        old.metadata == metadata &&
        old.role == role) {
      return old.child;
    }
    // Reuse unchanged row widgets across store snapshots, including while a
    // chat covers this retained route. Keep clock ticks local to each row.
    final child = _ClockedConversationRow(
      item: item,
      metadata: metadata,
      role: role,
      onTap: () => _openConversation(context, id),
    );
    _rowWidgets[id] = (
      item: item,
      metadata: metadata,
      role: role,
      child: child,
    );
    return child;
  }

  // -------- Navigation --------

  Future<void> _openNewChat(BuildContext context) async {
    // A saved agent opens a new chat directly. Without one, Apple builds
    // open Agents (they never offer a key form), and other platforms block
    // new-chat creation with the API-key sheet when the user has no way to
    // send a message: no API key and no usable free tier.
    final hasAgents = await hasSavedChatAgentEngines(ref);
    if (!mounted) return;
    // Apple builds only connect to agents that already exist: without a
    // saved agent, New chat leads to Agents and never offers a key form.
    if (!hasAgents && !ref.read(agentSetupOfferedProvider)) {
      if (!context.mounted) return;
      await Navigator.of(context).push<void>(
        platformPageRoute(builder: (_) => const HermesManagementScreen()),
      );
      return;
    }
    final canSend =
        hasAgents ||
        await boundedOr(
          ref.read(canSendMessagesProvider.future),
          fallback: false,
          within: InteractionBudgets.provider,
          onFailure: LogEvents.chatNewChatAdmissionDegraded,
        );
    if (!context.mounted) return;
    if (!canSend) {
      await _promptForApiKey(context);
      return;
    }
    await context.pushRoute(
      NewChatRoute(initialProjectId: _initialProjectId()),
    );
  }

  Future<void> _promptForApiKey(BuildContext context) async {
    final added = await showAppSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => const ApiKeyRequiredSheet(),
    );
    if (added == true) {
      ref.invalidate(canSendMessagesProvider);
      // Once the key is added, just open the new chat directly. No need to
      // re-check — the API key setup screen only returns true on success.
      if (!context.mounted) return;
      await context.pushRoute(
        NewChatRoute(initialProjectId: _initialProjectId()),
      );
    }
  }

  int? _initialProjectId() {
    final filter = _filter;
    return filter is ProjectFilter ? filter.projectId : null;
  }

  void _openConversation(BuildContext context, int conversationId) {
    ref.read(agentChatsRequestProvider.notifier).cancel();
    context.pushRoute(ChatRoute(conversationId));
  }

  void _openSearch(BuildContext context) {
    context.pushRoute(const SearchRoute());
  }

  void _openSettings(BuildContext context) {
    context.pushRoute(const SettingsRoute());
  }

  void _openSyncSettings(BuildContext context) {
    Navigator.push(
      context,
      platformPageRoute(builder: (_) => const SyncSettingsScreen()),
    );
  }
}

class _ClockedConversationRow extends ConsumerWidget {
  const _ClockedConversationRow({
    required this.item,
    required this.metadata,
    required this.role,
    required this.onTap,
  });
  final ConversationListItem item;
  final Conversation? metadata;
  final ConversationFamilyRole role;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context, WidgetRef ref) => ProjectedConversationRow(
    item: item,
    metadata: metadata,
    role: role,
    now: ref.watch(chatNowProvider),
    onTap: onTap,
  );
}

// ===================== + New chat =====================

class _NewChatButton extends StatelessWidget {
  final VoidCallback onTap;
  const _NewChatButton({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.xs,
        AppSpacing.l,
        10,
      ),
      child: Interactive(
        style: InteractiveStyle.newChat,
        onTap: onTap,
        semanticLabel: l10n.newChat,
        builder: (context, state, _) {
          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              AnimatedRotation(
                duration: AppMotion.accessible(context, AppMotion.med),
                curve: AppMotion.easeSpring,
                turns: state.hovered ? 0.25 : 0,
                child: const Icon(AppIcons.add, size: 18),
              ),
              const SizedBox(width: AppSpacing.s),
              Text(
                l10n.newChat,
                style: const TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// ===================== Search field =====================

class _SearchField extends StatelessWidget {
  final VoidCallback onTap;
  const _SearchField({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        0,
        AppSpacing.l,
        AppSpacing.s,
      ),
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
          ],
        ),
      ),
    );
  }
}

// ===================== Section header =====================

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
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        child: Text(
          title.toUpperCase(),
          style: AppTypography.mono.copyWith(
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
