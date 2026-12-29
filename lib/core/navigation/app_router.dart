// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../../services/logging/log_fields.dart';
import '../../features/desktop_takeover/application/desktop_attention_route.dart';
import '../../features/e2e/data/e2e_runtime_provider.dart';
import '../../services/security/app_lock_service.dart';
import '../../features/desktop_takeover/presentation/desktop_viewer_screen.dart';
import '../../features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:flutter/material.dart';
import '../../features/chat/domain/engine_ref.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:unbound_platform/unbound_platform.dart';

import '../../features/chat/domain/repositories/message_repository.dart'
    show SearchNavigationTarget;
import '../../features/assistant_hub/presentation/screens/assistant_hub_screen.dart';
import '../../features/agent/domain/agent_memory.dart';
import '../../features/chat/presentation/desktop/workspace_expand_strip.dart';
import '../../features/chat/presentation/screens/conversations_list_screen.dart';
import '../../features/chat/presentation/screens/chat_screen.dart';
import '../../features/chat/presentation/screens/search_screen.dart';
import '../../features/chat/presentation/widgets/adaptive_workspace_shell.dart';
import '../../home_shell_gate.dart';
import '../../features/models/presentation/screens/model_selection_screen.dart';
import '../../features/projects/presentation/screens/projects_screen.dart';
import '../../features/tasks/presentation/screens/tasks_screen.dart';
import '../../features/settings/presentation/screens/desktop_settings_shell.dart';
import '../../features/settings/presentation/screens/settings_screen.dart';
import '../../features/settings/presentation/navigation/password_recovery_navigation_observer.dart';
import '../../features/subscription/presentation/screens/subscription_screen.dart';
import '../../features/subscription/presentation/screens/device_management_screen.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../config/page_transitions.dart';
import '../config/motion.dart';
import '../config/app_chroma.dart';
import '../config/layout_class.dart';
import '../config/platform_ui.dart';
import 'app_routes.dart';
import 'chat_route_restoration.dart';
import 'chat_route_record.dart';
import 'notification_route_admission.dart';
import 'navigator_keys.dart';
import 'navigation_diagnostics.dart';
import 'update_flow_admission.dart';
import '../../shared/widgets/retained_route_semantics.dart';

/// Selected diagnostics transport, overridable without importing a vendor SDK.
final diagnosticsNavigationPortProvider = Provider<DiagnosticsSessionPort>(
  (ref) => platformDiagnostics,
);

/// App router (P112). Typed locations live in `app_routes.dart`; imperative
/// `platformPageRoute` pushes remain valid for leaf screens until their
/// features are restructured (P114 hub, P115 settings split, P122 shells).
final appRouterProvider = Provider<GoRouter>((ref) {
  ref.read(notificationRouteAdmissionProvider).beginStartup();
  final recoveryObservers = createRecoveryNavigationObservers(ref);
  final routeStore = ref.read(backgroundChatStoreProvider);
  final diagnostics = NavigationDiagnostics();
  final home = ref.read(updateFlowAdmissionProvider).homeNavigation;
  final expandStrip = WorkspaceExpandStripObserver();
  ref.onDispose(diagnostics.dispose);
  final router = GoRouter(
    navigatorKey: appNavigatorKey,
    initialLocation: HomeRoute.path,
    observers: [
      if (ref.read(diagnosticsNavigationPortProvider).createNavigationObserver()
          case final NavigatorObserver observer)
        observer,
      recoveryObservers[0],
      ChatRouteNavigationObserver(routeStore),
      diagnostics.observers[0],
    ],
    onException: (context, state, router) {
      AppLogger.instance.event(LogEvents.uiNavigationRedirectDegraded);
      router.go(HomeRoute.path);
    },
    routes: [
      // The startup/onboarding gate owns every destination. The workspace is
      // a second shell so desktop chrome remains mounted while its routed
      // child changes; mobile receives the same child without extra chrome.
      ShellRoute(
        observers: [
          recoveryObservers[1],
          ChatRouteNavigationObserver(routeStore),
          diagnostics.observers[1],
        ],
        builder: (_, state, child) =>
            _startupChild(home, diagnostics.observers[0], state, child),
        routes: [
          ShellRoute(
            observers: [
              recoveryObservers[2],
              ChatRouteNavigationObserver(routeStore),
              diagnostics.observers[2],
              expandStrip,
            ],
            pageBuilder: (_, state, child) => _workspacePage(
              home,
              diagnostics.observers[1],
              expandStrip,
              state,
              child,
            ),
            routes: [
              // Workspace destinations remain children of home so a cold
              // /chat/42, /search, /projects or /tasks link has home beneath it.
              GoRoute(
                path: HomeRoute.path,
                pageBuilder: (_, state) =>
                    _homePage(home, diagnostics.observers[2], state),
                routes: [
                  GoRoute(
                    path: 'desktop-help/:binding/:help',
                    pageBuilder: (context, state) => _platformPage(
                      state: state,
                      child: DesktopViewerScreen(
                        target: DesktopHelpTarget(
                          state.pathParameters['binding']!,
                          state.pathParameters['help']!,
                        ),
                      ),
                    ),
                  ),
                  // Literal 'chat/new' must precede the ':cid' pattern.
                  GoRoute(
                    path: 'chat/new',
                    pageBuilder: (context, state) => _platformPage(
                      state: state,
                      child: NewChatAutofocus(
                        autofocus:
                            state.uri.queryParameters[NewChatRoute
                                .autofocusParam] ==
                            'true',
                        child: Builder(
                          builder: (context) => ChatScreen(
                            initialAgentEngine:
                                state
                                        .uri
                                        .queryParameters['gateway']
                                        ?.isNotEmpty ==
                                    true
                                ? HermesEngine(
                                    gatewayId:
                                        state.uri.queryParameters['gateway']!,
                                  )
                                : null,
                            initialProjectId: int.tryParse(
                              state.uri.queryParameters[NewChatRoute
                                      .projectParam] ??
                                  '',
                            ),
                            desktopEmbedded: AppLayoutClass.of(context).isSplit,
                            onConversationCreated:
                                AppLayoutClass.of(context).isSplit
                                ? (id) => context.goRoute(ChatRoute(id))
                                : null,
                          ),
                        ),
                      ),
                    ),
                  ),
                  GoRoute(
                    path: 'chat/:cid',
                    redirect: (context, state) {
                      final cid =
                          state.pathParameters[ChatRoute.conversationParam];
                      return int.tryParse(cid ?? '') == null
                          ? HomeRoute.path
                          : null;
                    },
                    pageBuilder: (context, state) => _platformPage(
                      state: state,
                      child: Builder(
                        builder: (context) => ChatScreen(
                          conversationId: int.parse(
                            state.pathParameters[ChatRoute.conversationParam]!,
                          ),
                          searchNavigationTarget:
                              state.extra is SearchNavigationTarget
                              ? state.extra as SearchNavigationTarget
                              : _messageTargetFromUri(state.uri),
                          desktopEmbedded: AppLayoutClass.of(context).isSplit,
                        ),
                      ),
                    ),
                  ),
                  GoRoute(
                    path: 'search',
                    pageBuilder: (context, state) =>
                        AppLayoutClass.of(context).isSplit
                        ? _dialogPage(
                            context: context,
                            state: state,
                            child: const SearchScreen(),
                          )
                        : _platformPage(
                            state: state,
                            child: const SearchScreen(),
                          ),
                  ),
                  // Project detail pushes chats on this same navigator. A
                  // sibling of the workspace would clone the shell on re-entry.
                  GoRoute(
                    path: 'projects',
                    pageBuilder: (context, state) => _platformPage(
                      state: state,
                      child: const ProjectsScreen(),
                    ),
                  ),
                  // Tasks opens source chats on this navigator too, including
                  // when entered from the outer shell's reminder listener.
                  GoRoute(
                    path: 'tasks',
                    pageBuilder: (context, state) =>
                        _platformPage(state: state, child: const TasksScreen()),
                  ),
                ],
              ),
            ],
          ),
          GoRoute(
            path: SettingsRoute.path,
            pageBuilder: (context, state) => _platformPage(
              state: state,
              child: Builder(
                builder: (context) => AppLayoutClass.of(context).isSplit
                    ? const DesktopSettingsShell()
                    : const SettingsScreen(),
              ),
            ),
            routes: [
              GoRoute(
                path: 'devices',
                pageBuilder: (context, state) => _platformPage(
                  state: state,
                  child: const DeviceManagementScreen(),
                ),
              ),
            ],
          ),
          GoRoute(
            path: ModelSelectionRoute.path,
            pageBuilder: (context, state) {
              final child = ModelSelectionScreen(
                includeAgents:
                    state.uri.queryParameters[ModelSelectionRoute
                        .agentsParam] ==
                    'true',
                selectedModelKey: state
                    .uri
                    .queryParameters[ModelSelectionRoute.selectedParam],
              );
              return AppLayoutClass.of(context).isSplit
                  ? _dialogPage(context: context, state: state, child: child)
                  : _platformPage(state: state, child: child);
            },
          ),
          GoRoute(
            path: SubscriptionRoute.path,
            pageBuilder: (context, state) =>
                _platformPage(state: state, child: const SubscriptionScreen()),
          ),
          GoRoute(
            path: AssistantHubRoute.path,
            pageBuilder: (context, state) {
              final tab = AssistantHubTab.values.where(
                (t) =>
                    t.name ==
                    state.uri.queryParameters[AssistantHubRoute.tabParam],
              );
              return _platformPage(
                state: state,
                child: AssistantHubScreen(
                  initialTab: tab.isEmpty ? null : tab.single,
                  initialMemoryFilter: AgentMemoryFilter(
                    sourceAgentRunId: int.tryParse(
                      state.uri.queryParameters[AssistantHubRoute
                              .sourceAgentRunIdParam] ??
                          '',
                    ),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    ],
  );
  Future<bool> openAttention(String binding) async {
    bool blocked(String reason) {
      AppLogger.instance.event(
        LogEvents.agentDesktopAdmissionBlocked,
        releaseVisible: true,
        error: StateError('desktop_attention_blocked'),
        fields: {
          'operation': LogValue.token('attention_route'),
          'reason': LogValue.token(reason),
          'errorCode': LogValue.errorCode(AppErrorCode.desktopAdmissionBlocked),
        },
      );
      return false;
    }

    if (ref.read(isAppLockedProvider)) return blocked('app_locked');
    final runtime = await ref.read(hermesE2eRuntimeProvider.future);
    final target = await runtime.desktopHelp(binding);
    if (!ref.mounted || ref.read(isAppLockedProvider) || target == null) {
      return blocked('current_help_unavailable');
    }
    final context = appNavigatorKey.currentContext;
    if (context == null || !context.mounted) {
      return blocked('route_unavailable');
    }
    await openDesktopAttention(
      context,
      resolveCurrentHelp: () async {
        if (ref.read(isAppLockedProvider)) return null;
        return runtime.desktopHelp(binding);
      },
    );
    return true;
  }

  DesktopAttentionEntrypoint.open = openAttention;
  ref.onDispose(() {
    if (identical(DesktopAttentionEntrypoint.open, openAttention)) {
      DesktopAttentionEntrypoint.open = null;
    }
  });
  ref.onDispose(router.dispose);
  return router;
});

Widget _startupChild(
  UpdateHomeNavigation home,
  DiagnosticNavigationObserver observer,
  GoRouterState state,
  Widget child,
) => ChatRouteRestoration(
  location: state.uri,
  child: HomeShellGate(
    location: state.uri,
    child: home.witness(UpdateHomeNavigator.root, observer, child),
  ),
);

Page<void> _workspacePage(
  UpdateHomeNavigation home,
  DiagnosticNavigationObserver observer,
  WorkspaceExpandStripObserver expandStrip,
  GoRouterState state,
  Widget child,
) => NoTransitionPage<void>(
  key: const ValueKey('adaptive-workspace-shell-page'),
  child: home.witness(
    UpdateHomeNavigator.startup,
    observer,
    WorkspaceExpandStripRoutes(
      observer: expandStrip,
      child: AdaptiveWorkspaceShell(location: state.uri, child: child),
    ),
  ),
);

Page<dynamic> _homePage(
  UpdateHomeNavigation home,
  DiagnosticNavigationObserver observer,
  GoRouterState state,
) => _platformPage(
  state: state,
  child: Builder(
    builder: (context) => AppLayoutClass.of(context).isSplit
        ? ChatScreen(
            desktopEmbedded: true,
            onConversationCreated: (id) => context.goRoute(ChatRoute(id)),
          )
        : home.witness(
            UpdateHomeNavigator.workspace,
            observer,
            const ConversationsListScreen(),
          ),
  ),
);

/// Mirrors `platformPageRoute` semantics for router pages. Route names exclude
/// query strings and fragments so OAuth credentials never become navigation
/// breadcrumbs; the debug-control `route_is` predicate still sees the path.
Page<T> _platformPage<T>({
  required GoRouterState state,
  required Widget child,
}) {
  // A covered route drops its semantics geometry updates unless it owns a
  // boundary; without one, a banner that moves it while covered leaves
  // TalkBack focus offset after it returns (N12).
  child = RetainedRouteSemantics(child: child);
  if (PlatformUI.isDesktop) {
    return CustomTransitionPage<T>(
      key: state.pageKey,
      name: state.uri.path,
      transitionDuration: AppMotion.fast,
      reverseTransitionDuration: AppMotion.fast,
      transitionsBuilder: (context, animation, secondaryAnimation, child) =>
          const AppPageTransitionsBuilder().buildTransitions(
            MaterialPageRoute(builder: (_) => child),
            context,
            animation,
            secondaryAnimation,
            child,
          ),
      child: child,
    );
  }
  // One bounded route duration in both directions.
  return CustomTransitionPage<T>(
    key: state.pageKey,
    name: state.uri.path,
    transitionDuration: AppMotion.slow,
    reverseTransitionDuration: AppMotion.slow,
    transitionsBuilder: (context, animation, secondaryAnimation, child) =>
        const AppPageTransitionsBuilder().buildTransitions(
          MaterialPageRoute(builder: (_) => child),
          context,
          animation,
          secondaryAnimation,
          child,
        ),
    child: child,
  );
}

Page<T> _dialogPage<T>({
  required BuildContext context,
  required GoRouterState state,
  required Widget child,
}) => CustomTransitionPage<T>(
  key: state.pageKey,
  name: state.uri.path,
  opaque: false,
  barrierDismissible: true,
  barrierColor: context.chroma.scrim,
  barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
  transitionDuration: AppMotion.med,
  reverseTransitionDuration: AppMotionFx.dialogExit,
  transitionsBuilder: (context, animation, secondaryAnimation, child) {
    if (AppMotion.reduce(context)) return child;
    final entering = CurvedAnimation(
      parent: animation,
      curve: AppMotion.easeOut,
      reverseCurve: AppMotion.easeOut.flipped,
    );
    return FadeTransition(
      opacity: entering,
      child: ScaleTransition(
        scale: Tween<double>(
          begin: animation.status == AnimationStatus.reverse ? .97 : .96,
          end: 1,
        ).animate(entering),
        child: child,
      ),
    );
  },
  child: child,
);

/// Reads a content-free message deep link after process restoration.
SearchNavigationTarget? _messageTargetFromUri(Uri uri) {
  final cid = int.tryParse(uri.pathSegments.last);
  final mid = int.tryParse(uri.queryParameters['message'] ?? '');
  if (cid == null || mid == null || mid <= 0) return null;
  return SearchNavigationTarget(conversationId: cid, messageId: mid);
}
