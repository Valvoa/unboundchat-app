// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/layout_class.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../settings/presentation/screens/desktop_settings_shell.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../../core/config/sidebar_collapse_preference.dart';
import '../providers/chat_engine_ports.dart';
import '../providers/conversation_list_ports.dart';
import 'conversations_filter.dart';

/// The identity and database graph that own a chat filter.
typedef AgentChatsScope = ({
  LocalDataIdentity identity,
  LocalDataWorkAdmissionBarrier barrier,
  int generation,
});

final agentChatsScopeProvider = Provider<AgentChatsScope?>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final barrier = ref.watch(localDataWorkAdmissionBarrierProvider);
  // The barrier advances its generation before the controller publishes access.
  if (ref.watch(localDataPartitionAccessProvider) !=
      LocalDataPartitionAccess.ready) {
    return null;
  }
  return (
    identity: identity,
    barrier: barrier,
    generation: barrier.graphGeneration,
  );
});

typedef AgentChatsHandoff = ({
  String gatewayId,
  AgentChatsScope? scope,
  Object token,
});

/// Maximum wait for the destination catalog and conversation list to load.
const agentChatsHandoffTimeout = Duration(seconds: 30);

/// A one-shot action owned by the navigation that requested it.
final agentChatsRequestProvider =
    NotifierProvider<AgentChatsRequest, AgentChatsHandoff?>(
      AgentChatsRequest.new,
    );

class AgentChatsRequest extends Notifier<AgentChatsHandoff?> {
  Timer? _timeout;
  VoidCallback? _stopWatchingRoute;

  @override
  AgentChatsHandoff? build() {
    ref.onDispose(_stopWaiting);
    ref.listen(agentChatsScopeProvider, (_, _) {
      final handoff = state;
      if (handoff != null) {
        _drop(handoff, AppErrorCode.pendingIdentityActionIdentityMismatch);
      }
    });
    return null;
  }

  void show(String gatewayId, {GoRouter? router}) {
    cancel();
    final handoff = (
      gatewayId: gatewayId,
      scope: ref.read(agentChatsScopeProvider),
      token: Object(),
    );
    state = handoff;
    _timeout = Timer(
      agentChatsHandoffTimeout,
      () => _drop(handoff, AppErrorCode.pendingIdentityActionExpired),
    );
    if (router != null) _watchRoute(router, handoff);
    AppLogger.instance.event(
      LogEvents.uiPendingIdentityActionRecorded,
      fields: {'operation': LogValue.token('agent_chats_filter')},
    );
  }

  void _watchRoute(GoRouter router, AgentChatsHandoff handoff) {
    final information = router.routeInformationProvider;
    final delegate = router.routerDelegate;
    var location = information.value;
    // The Settings redirect can still be arriving at Home. Observe new
    // navigation immediately, and committed route changes after arrival.
    var destination = delegate.currentConfiguration;
    var arrived = false;
    void onNavigation() {
      final next = information.value;
      if ((next.state is RouteInformationState && !identical(location, next)) ||
          (arrived && destination != delegate.currentConfiguration)) {
        _drop(handoff, AppErrorCode.pendingIdentityActionSuperseded);
      }
    }

    information.addListener(onNavigation);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!ref.mounted || state != handoff) return;
      location = information.value;
      destination = delegate.currentConfiguration;
      arrived = true;
      delegate.addListener(onNavigation);
    });
    _stopWatchingRoute = () {
      information.removeListener(onNavigation);
      delegate.removeListener(onNavigation);
    };
  }

  void cancel() {
    final handoff = state;
    if (handoff != null) {
      _drop(handoff, AppErrorCode.pendingIdentityActionSuperseded);
    }
  }

  void _drop(AgentChatsHandoff handoff, String errorCode) {
    if (state == handoff) {
      _finish(LogEvents.uiPendingIdentityActionDropped, errorCode);
    }
  }

  AgentChatsScope? take(AgentChatsHandoff handoff) {
    if (state != handoff) return null;
    final scope = handoff.scope;
    if (scope == null || scope != ref.read(agentChatsScopeProvider)) {
      _drop(handoff, AppErrorCode.pendingIdentityActionIdentityMismatch);
      return null;
    }
    _finish(LogEvents.uiPendingIdentityActionResumed);
    return scope;
  }

  void _stopWaiting() {
    _timeout?.cancel();
    _timeout = null;
    _stopWatchingRoute?.call();
    _stopWatchingRoute = null;
  }

  void _finish(LogEvent event, [String? errorCode]) {
    _stopWaiting();
    state = null;
    AppLogger.instance.event(
      event,
      fields: {
        'operation': LogValue.token('agent_chats_filter'),
        if (errorCode != null) 'errorCode': LogValue.errorCode(errorCode),
      },
    );
  }
}

/// The agents in a snapshot authoritative enough to confirm removal.
List<ChatAgentEngine>? settledAgentChatsCatalog(
  AsyncValue<ChatEngineCatalog> catalog,
) {
  final value = catalog.asData?.value;
  if (catalog.isLoading || value?.state == ChatEngineCatalogState.unavailable) {
    return null;
  }
  return value?.agents;
}

ChatAgentEngine? _findAgent(ChatEngineCatalog? catalog, String gatewayId) =>
    catalog?.agents
        .where((agent) => agent.engine.gatewayId == gatewayId)
        .firstOrNull;

bool _agentRemoved(AsyncValue<ChatEngineCatalog> catalog, String gatewayId) =>
    settledAgentChatsCatalog(
      catalog,
    )?.every((agent) => agent.engine.gatewayId != gatewayId) ??
    false;

/// Watches navigation and agent removal even before the list has loaded.
void watchAgentChatsDestination(BuildContext context, WidgetRef ref) {
  final handoff = ref.watch(agentChatsRequestProvider);
  if (handoff == null) return;
  final isCurrent = ModalRoute.isCurrentOf(context) != false;
  final catalog = ref.watch(chatEngineCatalogProvider);
  if (isCurrent && !_agentRemoved(catalog, handoff.gatewayId)) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) return;
    final request = ref.read(agentChatsRequestProvider.notifier);
    if (ModalRoute.of(context)?.isCurrent == false) {
      request._drop(handoff, AppErrorCode.pendingIdentityActionSuperseded);
      return;
    }
    if (_agentRemoved(ref.read(chatEngineCatalogProvider), handoff.gatewayId)) {
      request._drop(handoff, AppErrorCode.agentSelectionUnavailable);
    }
  });
}

/// Delivers the request once the visible list and target agent are ready.
void handleAgentChatsRequest(
  BuildContext context,
  WidgetRef ref,
  void Function(ChatAgentEngine, AgentChatsScope) apply,
) {
  final handoff = ref.watch(agentChatsRequestProvider);
  if (handoff == null) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) return;
    final catalog = ref.read(chatEngineCatalogProvider);
    if (catalog.isLoading) return;
    final agent = _findAgent(catalog.asData?.value, handoff.gatewayId);
    if (agent == null) return;
    final scope = ref.read(agentChatsRequestProvider.notifier).take(handoff);
    if (scope != null) apply(agent, scope);
  });
}

/// Uses the current list feed, including its empty-agent and archive rules.
class AgentChatsSettingsRow extends ConsumerWidget {
  const AgentChatsSettingsRow({required this.gatewayId, super.key});

  final String gatewayId;

  void _show(BuildContext context, WidgetRef ref) {
    final layout = AppLayoutClass.of(context);
    final request = ref.read(agentChatsRequestProvider.notifier);
    if (layout.isSplit) {
      ref
          .read(sidebarManualCollapseProvider.notifier)
          .reveal(autoCollapsed: AppLayoutClass.sidebarAutoCollapsed(context));
    }
    final settings = context
        .findAncestorStateOfType<State<DesktopSettingsShell>>();
    final navigator = Navigator.of(settings?.context ?? context);
    final router = GoRouter.maybeOf(context);
    if (!navigator.canPop()) {
      router?.go(HomeRoute.path);
    } else if (layout.isSplit) {
      navigator.pop();
      if (router != null && router.state.uri.path == ProjectsRoute.path) {
        router.go(HomeRoute.path);
      }
    } else {
      navigator.popUntil((route) => route.isFirst);
    }
    request.show(gatewayId, router: router);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final items = ref.watch(visibleConversationListViewProvider).asData?.value;
    final count = AgentChatsFilter(
      gatewayId,
    ).applyItems(items ?? [], []).length;
    // Keep the catalog live while Settings covers the destination or the
    // sidebar is absent.
    if (count > 0) ref.watch(chatEngineCatalogProvider);
    final title = l10n.agentChatsRowTitle;
    final subtitle = l10n.agentChatsRowCount(count);
    return SettingsRow(
      key: ValueKey('agent-chats-$gatewayId'),
      icon: PhosphorIconsRegular.chats,
      title: title,
      subtitle: subtitle,
      semanticLabel: '$title. $subtitle',
      enabled: count > 0,
      onTap: count == 0 ? null : () => _show(context, ref),
    );
  }
}

/// Retains the active agent's last known name through catalog failures.
class AgentChatsLabel {
  AgentChatsLabel([this._name]);

  String? _name;
  Object? _reportedError;

  String title(
    AppLocalizations l10n,
    ChatAgentEngine? agent,
    AsyncValue<ChatEngineCatalog> catalog,
  ) {
    _name = agent?.label ?? _name;
    final error = catalog.error;
    if (error != null && !identical(error, _reportedError)) {
      AppLogger.instance.event(
        LogEvents.modelEngineCatalogLoadDegraded,
        fields: {
          'stage': LogValue.token('agent_chats_filter'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSelectionUnavailable,
          ),
        },
      );
    }
    _reportedError = error;
    final name = _name;
    return name == null ? l10n.agentChatsRowTitle : l10n.agentChatsHeader(name);
  }

  String emptyTitle(AppLocalizations l10n) {
    final name = _name;
    return name == null
        ? l10n.agentChatsRowCount(0)
        : l10n.agentChatsEmpty(name);
  }
}

/// The existing Recent heading with a trailing action for the filtered view.
class AgentChatsHeader extends StatelessWidget {
  const AgentChatsHeader({
    required this.title,
    required this.onClose,
    super.key,
  });

  final Widget title;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
    child: Row(
      children: [
        Expanded(child: Semantics(header: true, child: title)),
        FocusTraversalOrder(
          order: const NumericFocusOrder(1),
          child: Interactive(
            style: InteractiveStyle.iconGhost,
            size: const Size.square(44),
            semanticLabel: AppLocalizations.of(context)!.agentChatsShowAll,
            onTap: onClose,
            child: Icon(
              AppIcons.close,
              size: 16,
              color: context.chroma.textTertiary,
            ),
          ),
        ),
      ],
    ),
  );
}

void revealAgentChats(GlobalKey headerKey, String label) {
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final context = headerKey.currentContext;
    if (context == null) return;
    unawaited(
      Scrollable.ensureVisible(
        context,
        alignment: 0,
        duration: AppMotion.accessible(context, AppMotion.med),
        curve: AppMotion.easeOut,
      ),
    );
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        AppLocalizations.of(context)!.agentChatsShownAnnouncement(label),
        Directionality.of(context),
      ),
    );
  });
}
