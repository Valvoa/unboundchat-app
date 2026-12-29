// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../chat/domain/conversation_list_item.dart';
import '../../../chat/data/providers/conversation_list_provider.dart'
    show pendingAgentEngineProfilesProvider;
import '../../../e2e/data/agent_profile_provider.dart';
import '../../../e2e/presentation/add_code_page.dart';
import '../../../chat/domain/engine_ref.dart';
import '../../../chat/presentation/providers/chat_engine_ports.dart';
import '../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../hermes/presentation/widgets/agent_rename_action.dart';
import '../providers/picker_agent_prefs.dart';
export '../../../hermes/presentation/widgets/agent_rename_action.dart'
    show showAgentRenameDialog;
import 'model_row.dart' show ModelFavoriteStar;

/// The Hermes filter of the model picker, sharing its row and focus treatment.
class ModelPickerAgents extends ConsumerStatefulWidget {
  const ModelPickerAgents({
    super.key,
    required this.searchQuery,
    required this.onSelected,
  });
  final String searchQuery;
  final ValueChanged<HermesEngine> onSelected;

  @override
  ConsumerState<ModelPickerAgents> createState() => _ModelPickerAgentsState();
}

class _ModelPickerAgentsState extends ConsumerState<ModelPickerAgents> {
  final _watch = Stopwatch()..start();

  @override
  void initState() {
    super.initState();
    // The data provider owns load starts and exactly-once attempt settlement.
    // This listener only reports the presentation's unavailable-state fallback.
    ref.listenManual(chatEngineCatalogProvider, (_, next) {
      final catalog = next.asData?.value;
      if (catalog == null || catalog.state == ChatEngineCatalogState.ready) {
        return;
      }
      AppLogger.instance.event(
        LogEvents.modelEngineCatalogLoadDegraded,
        fields: {
          'count': LogValue.count(catalog.agents.length),
          'state': LogValue.token(catalog.state.name),
          'elapsedMs': LogValue.elapsed(_watch.elapsed),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSelectionUnavailable,
          ),
          'errorRuntimeType': LogValue.errorType(
            StateError('catalog_admission'),
          ),
        },
      );
    }, fireImmediately: true);
    // The bounded provider reports the cause immediately. Record the picker's
    // unavailable read at settlement too, before a later frame renders Retry.
    ref.listenManual(boundedChatEngineCatalogProvider, (previous, next) {
      if (next.error case final error?) {
        if (identical(previous?.error, error)) return;
        AppLogger.instance.event(
          LogEvents.modelEngineCatalogLoadDegraded,
          fields: {
            ...asyncReadFailureFields(error),
            'state': LogValue.token('unavailable'),
            'elapsedMs': LogValue.elapsed(_watch.elapsed),
          },
          error: error,
        );
      }
    }, fireImmediately: true);
  }

  @override
  Widget build(BuildContext context) {
    final live = ref.watch(chatEngineCatalogProvider);
    final first = ref.watch(boundedChatEngineCatalogProvider);
    final identityPending = ref.watch(pendingAgentEngineProfilesProvider);
    final state = identityPending && !live.hasError && !first.hasError
        ? const AsyncLoading<ChatEngineCatalog>()
        : live.isLoading
        ? first
        : live;
    return state.view(
      event: state.error is TimeoutException
          ? LogEvents.modelEngineCatalogLoadTimedOut
          : LogEvents.modelEngineCatalogLoadFailed,
      onRetry: () {
        ref.invalidate(chatEngineCatalogProvider);
        ref.invalidate(boundedChatEngineCatalogProvider);
      },
      data: (catalog) => _list(context, catalog),
    );
  }

  Widget _list(BuildContext context, ChatEngineCatalog catalog) {
    final l10n = AppLocalizations.of(context)!;
    final matches = catalog.agents
        .where((a) => a.label.toLowerCase().contains(widget.searchQuery))
        .toList();
    return ListView(
      padding: EdgeInsets.only(
        bottom: MediaQuery.viewPaddingOf(context).bottom,
      ),
      children: [
        const AddCodeEntryRow(),
        if (catalog.state != ChatEngineCatalogState.ready)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Text(
              catalog.state == ChatEngineCatalogState.signedOut
                  ? l10n.signedOut
                  : l10n.enginePickerUnavailable,
            ),
          ),
        for (final agent in matches)
          ModelPickerAgentRow(
            agent: agent,
            enabled:
                catalog.state == ChatEngineCatalogState.ready &&
                agent.canCreateDraft,
            onSelected: widget.onSelected,
          ),
        if (matches.isEmpty && catalog.agents.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Text(l10n.noResultsFound),
          ),
        if (catalog.agents.isEmpty)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: TextButton.icon(
              onPressed: () => Navigator.of(context).push<void>(
                platformPageRoute(
                  builder: (_) => const HermesManagementScreen(),
                ),
              ),
              icon: const Icon(AppIcons.add),
              label: Text(l10n.enginePickerConnectServer),
            ),
          ),
      ],
    );
  }
}

/// Use the catalog's saved availability in both the picker and new-chat header.
String modelPickerAgentAvailability(
  AppLocalizations l10n,
  ConversationListAvailability availability,
) => switch (availability) {
  ConversationListAvailability.available => l10n.enginePickerAvailable,
  ConversationListAvailability.unavailable => l10n.syncOffline,
  ConversationListAvailability.unknown => l10n.unknown,
  ConversationListAvailability.missing => l10n.enginePickerUnavailable,
};

/// One agent in the model picker: the same row as a model, with rename and a
/// favorite star in place of model settings.
class ModelPickerAgentRow extends ConsumerWidget {
  const ModelPickerAgentRow({
    required this.agent,
    required this.enabled,
    required this.onSelected,
    super.key,
  });

  final ChatAgentEngine agent;
  final bool enabled;
  final ValueChanged<HermesEngine> onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final id = agent.engine.gatewayId;
    final engineName = agent.engine.kind == AgentEngineKind.openclaw
        ? 'OpenClaw'
        : 'Hermes';
    final profile = ref.watch(agentProfileProvider(id));
    final awaitingApproval =
        profile.state == AgentProfileState.approvalRequired;
    final effectiveAvailability = profile.state == AgentProfileState.unreachable
        ? ConversationListAvailability.unavailable
        : agent.availability;
    final status = awaitingApproval
        ? l10n.agentWaitingForApproval
        : modelPickerAgentAvailability(l10n, effectiveAvailability);
    final availability = '$engineName · $status';
    final favorite = ref.watch(pickerFavoriteAgentsProvider).contains(id);
    return Interactive(
      key: ValueKey('engine-agent-$id'),
      style: InteractiveStyle.modelRow,
      enabled: enabled,
      semanticLabel: '${agent.label}, $availability',
      onTap: () => onSelected(agent.engine),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: BorderRadius.circular(AppRadius.tile),
            ),
            child: Icon(
              AppIcons.server,
              size: 20,
              color: context.chroma.textSecondary,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(agent.label, style: AppTypography.rowTitle),
                const SizedBox(height: 2),
                Text(
                  availability,
                  style: AppTypography.supporting.copyWith(
                    color: awaitingApproval
                        ? context.chroma.warning
                        : context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 4),
          SizedBox.square(
            dimension: 44,
            child: Interactive(
              key: ValueKey('engine-agent-rename-$id'),
              style: InteractiveStyle.iconGhost,
              semanticLabel: l10n.renameAgent,
              onTap: () => renameAgent(context, ref, id, agent.label),
              child: Icon(
                AppIcons.edit,
                size: 20,
                color: context.chroma.textSecondary,
              ),
            ),
          ),
          ModelFavoriteStar(
            key: ValueKey('engine-agent-favorite-$id'),
            isFavorite: favorite,
            label: l10n.modelFavoriteToggle,
            onToggle: () => toggleAgentFavorite(context, ref, id),
          ),
        ],
      ),
    );
  }
}
