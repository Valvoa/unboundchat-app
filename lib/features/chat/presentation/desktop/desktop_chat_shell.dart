// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/layout_class.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/sidebar_collapse_preference.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/shortcuts/keyboard_shortcuts.dart';
import '../../../../services/free_tier/free_tier_providers.dart';
import '../../../../services/storage/secure_storage_service.dart'
    show ApiProvider;
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../byoc/data/agent_setup_policy.dart';
import '../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../settings/presentation/screens/api_key_setup_screen.dart';
import '../../../settings/presentation/screens/desktop_settings_shell.dart';
import '../../../settings/presentation/screens/sync_settings_screen.dart';
import 'chat_sidebar.dart';
import '../providers/chat_engine_ports.dart';
import 'chat_sidebar_rail.dart';
import 'sidebar_toggle.dart';
import 'workspace_expand_strip.dart';

/// Desktop half of the router-owned adaptive workspace shell.
class DesktopChatShell extends ConsumerStatefulWidget {
  const DesktopChatShell({
    super.key,
    required this.location,
    required this.selectedConversationId,
    required this.child,
  });

  final Uri location;
  final int? selectedConversationId;
  final Widget child;

  @override
  ConsumerState<DesktopChatShell> createState() => _DesktopChatShellState();
}

class _DesktopChatShellState extends ConsumerState<DesktopChatShell> {
  SidebarFilter _filter = const SidebarAllChats();
  bool _revealSidebar = false;
  Timer? _revealTimer;
  final _collapseFocus = FocusNode();
  final _expandFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _revealSidebar = FirstViewOnce('conversation-sidebar').claim();
    if (_revealSidebar) {
      _revealTimer = Timer(AppMotion.stagger * 24 + AppMotion.slow, () {
        if (mounted) setState(() => _revealSidebar = false);
      });
    }
  }

  @override
  void dispose() {
    _revealTimer?.cancel();
    _collapseFocus.dispose();
    _expandFocus.dispose();
    super.dispose();
  }

  void _selectConversation(int id) {
    if (widget.selectedConversationId == id) return;
    context.goRoute(ChatRoute(id));
  }

  Future<void> _openNewChat() async {
    final hasAgents = await hasSavedChatAgentEngines(ref);
    if (!mounted) return;
    // Apple builds only connect to agents that already exist: without a
    // saved agent, New chat leads to Agents and never offers a key form.
    if (!hasAgents && !ref.read(agentSetupOfferedProvider)) {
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
    if (!mounted) return;
    if (!canSend) {
      final added = await Navigator.of(context).push<bool>(
        platformPageRoute(
          builder: (_) => const DesktopSettingsShell(
            initialCategory: SettingsCategory.ai,
            closeOnInitialPaneResult: true,
            initialPaneBuilder: _openRouterApiKeySetup,
          ),
        ),
      );
      if (added != true) return;
      if (!mounted) return;
      ref.invalidate(canSendMessagesProvider);
    }
    context.goRoute(
      NewChatRoute(
        initialProjectId: _filter is SidebarProjectFilter
            ? (_filter as SidebarProjectFilter).projectId
            : null,
      ),
    );
  }

  void _openSearch() {
    if (widget.location.path == SearchRoute.path) return;
    context.pushRoute(const SearchRoute());
  }

  void _openSettings() {
    context.pushRoute(const SettingsRoute());
  }

  void _changeFilter(SidebarFilter filter) {
    setState(() => _filter = filter);

    // A project filter also scopes the blank desktop workspace. Keep that
    // relationship in the URL so refresh/back and window restoration do not
    // depend on shell-local state.
    if (widget.selectedConversationId != null) return;
    final path = widget.location.path;
    if (path != HomeRoute.path && path != NewChatRoute.path) return;
    if (filter is SidebarProjectFilter) {
      context.goRoute(NewChatRoute(initialProjectId: filter.projectId));
      return;
    }
    if (path == NewChatRoute.path &&
        widget.location.queryParameters.containsKey(
          NewChatRoute.projectParam,
        )) {
      context.goRoute(const NewChatRoute());
    }
  }

  void _openSyncSettings() {
    Navigator.of(context).push(
      platformPageRoute(
        builder: (_) => const DesktopSettingsShell(
          initialCategory: SettingsCategory.data,
          initialPaneBuilder: _syncSettingsPane,
        ),
      ),
    );
  }

  void _toggleSidebar(bool collapsed, {bool moveFocus = false}) {
    unawaited(
      ref.read(sidebarManualCollapseProvider.notifier).setManual(collapsed),
    );
    if (!moveFocus) return;
    final next = collapsed ? _expandFocus : _collapseFocus;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && next.context != null) next.requestFocus();
    });
  }

  Widget _sidebar(AppLayoutClass layout, bool collapsed) {
    final touch = layout == AppLayoutClass.splitTouch;
    return SizedBox(
      width: touch
          ? AppLayout.sidebarSplit
          : collapsed
          ? AppLayout.sidebarRail
          : AppLayout.sidebarDesktop,
      child: collapsed
          ? ChatSidebarRail(
              selectedConversationId: widget.selectedConversationId,
              onSelectConversation: _selectConversation,
              onNewChat: _openNewChat,
              onOpenSearch: _openSearch,
              onOpenSettings: _openSettings,
              onExpand: () => _toggleSidebar(false),
              expandFocusNode: _expandFocus,
            )
          : ChatSidebar(
              selectedConversationId: widget.selectedConversationId,
              filter: _filter,
              onFilterChanged: _changeFilter,
              onSelectConversation: _selectConversation,
              onNewChat: _openNewChat,
              onOpenSearch: _openSearch,
              onOpenSettings: _openSettings,
              onOpenSyncSettings: _openSyncSettings,
              revealRows: _revealSidebar,
              onCollapse: () => _toggleSidebar(true),
              collapseFocusNode: _collapseFocus,
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final layout = AppLayoutClass.of(context);
    final showSidebar = widget.location.path != ProjectsRoute.path;
    final manualCollapse = ref.watch(sidebarManualCollapseProvider);
    final collapsed =
        manualCollapse ?? AppLayoutClass.sidebarAutoCollapsed(context);
    final touch = layout == AppLayoutClass.splitTouch;
    final hideTouchSidebar = showSidebar && touch && collapsed;
    final expand = SidebarToggle(
      expanded: false,
      onTap: () => _toggleSidebar(false),
      focusNode: _expandFocus,
    );
    // A pushed full page has no Expand of its own; the strip provides the
    // only one, so headers that read the scope fall back to Back.
    final showStrip =
        hideTouchSidebar && WorkspaceExpandStrip.pushedPageOnTop(context);
    final workspace = AppShortcutsWrapper(
      onNewConversation: _openNewChat,
      onOpenSettings: _openSettings,
      onOpenSearch: _openSearch,
      child: Scaffold(
        backgroundColor: context.chroma.canvas,
        body: Row(
          children: [
            // Projects keeps its full canvas while this shell retains the
            // sidebar filter for the chat pushed above the project detail.
            if (showSidebar && !hideTouchSidebar) _sidebar(layout, collapsed),
            Expanded(
              child: SidebarExpandScope(
                expand: hideTouchSidebar && !showStrip ? expand : null,
                child: touch
                    ? Semantics(
                        // Route barriers belong to the workspace navigator.
                        // The tablet sidebar remains interactive beside it.
                        container: true,
                        explicitChildNodes: true,
                        child: SafeArea(
                          left: false,
                          right: false,
                          top: showSidebar,
                          bottom: showSidebar,
                          child: Row(
                            children: [
                              WorkspaceExpandStrip(
                                visible: showStrip,
                                toggle: expand,
                              ),
                              Expanded(child: widget.child),
                            ],
                          ),
                        ),
                      )
                    : widget.child,
              ),
            ),
          ],
        ),
      ),
    );
    return Actions(
      actions: {
        SidebarKeyboardActivateIntent:
            CallbackAction<SidebarKeyboardActivateIntent>(
              onInvoke: (intent) {
                _toggleSidebar(intent.collapse, moveFocus: true);
                return null;
              },
            ),
      },
      child: workspace,
    );
  }
}

Widget _openRouterApiKeySetup(BuildContext context) {
  return const ApiKeySetupScreen(provider: ApiProvider.openRouter);
}

Widget _syncSettingsPane(BuildContext context) {
  return const SyncSettingsScreen();
}
