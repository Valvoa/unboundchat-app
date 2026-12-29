// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../desktop/sidebar_toggle.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/export/agent_log_export_providers.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/provider_logo.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import '../../../../shared/widgets/open_rail/pixel_fx_anchor.dart';
import '../../../agent/presentation/widgets/agent_chat_settings_sheet.dart';
import '../../../agent/presentation/widgets/agent_log_export_dialog.dart';
import '../../../agent/data/providers/agent_run_state_provider.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../projects/data/repositories/project_repository.dart';
import '../../../projects/presentation/providers/project_providers.dart';
import '../../../projects/presentation/providers/runtime_project_providers.dart';
import '../../../projects/presentation/widgets/project_files_sheet.dart';
import '../../../projects/presentation/widgets/project_picker_sheet.dart';
import '../providers/chat_providers.dart';
import '../providers/chat_engine_ports.dart';
import '../../domain/engine_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import 'conversation_actions.dart';
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'system_prompt_selector.dart';

/// Advances only after a user picks a different model.
final modelPillMorphTickProvider =
    NotifierProvider<ModelPillMorphTickNotifier, int>(
      ModelPillMorphTickNotifier.new,
    );

/// Revision advanced after a user selects a different model.
class ModelPillMorphTickNotifier extends Notifier<int> {
  @override
  int build() => 0;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  int get state => super.state;

  @override
  set state(int value) => super.state = value;

  @override
  bool updateShouldNotify(int previous, int next) => !identical(previous, next);
}

final _modelPickerRequestProvider =
    NotifierProvider<_ModelPickerRequestNotifier, Object?>(
      _ModelPickerRequestNotifier.new,
    );

/// Ownership token for the currently active model picker.
class _ModelPickerRequestNotifier extends Notifier<Object?> {
  @override
  Object? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  Object? get state => super.state;

  @override
  set state(Object? value) => super.state = value;

  @override
  bool updateShouldNotify(Object? previous, Object? next) =>
      !identical(previous, next);
}

/// Compatibility entry for the empty-chat host; helper/persona pickers keep
/// their existing ModelSelectionRoute entry points.
Future<void> openChatModelPicker(
  BuildContext context,
  WidgetRef ref, {
  int? conversationId,
}) => openChatEnginePicker(context, ref, conversationId: conversationId);

/// One ownership-fenced selection transaction for both engines.
Future<void> openChatEnginePicker(
  BuildContext context,
  WidgetRef ref, {
  int? conversationId,
  HermesEngine? draftAgentEngine,
}) async {
  final identity = ref.read(localDataIdentityProvider);
  final enginePort = ref.read(chatEnginePortProvider);
  final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.graphGeneration;
  final inputAllowed = LockOverlay.captureInputAdmission(context);
  final route = ModalRoute.of(context);
  var ownerCurrent = true;
  bool currentOwner() =>
      context.mounted &&
      ownerCurrent &&
      inputAllowed() &&
      (route?.isCurrent ?? true) &&
      barrier.isCurrentGeneration(identity, generation) &&
      ref.read(localDataIdentityProvider) == identity &&
      ref.read(localDataPartitionAccessProvider) ==
          LocalDataPartitionAccess.ready;
  if (!currentOwner()) return;
  final identitySubscription = ref.listenManual(
    localDataIdentityProvider,
    (_, _) => ownerCurrent = false,
  );
  final accessSubscription = ref.listenManual(
    localDataPartitionAccessProvider,
    (_, _) => ownerCurrent = false,
  );
  // Keep the exact catalog alive across picker dismissal and route handoff.
  // A bare read can see a fresh loading value after autoDispose retires it.
  final catalogSubscription = ref.listenManual(
    chatEngineCatalogProvider,
    (_, _) {},
  );
  final request = Object();
  ref.read(_modelPickerRequestProvider.notifier).state = request;
  bool current() =>
      currentOwner() &&
      identical(ref.read(_modelPickerRequestProvider), request) &&
      identical(ref.read(chatEnginePortProvider), enginePort);
  try {
    if (!current()) return;
    EngineRef? currentEngine = draftAgentEngine;
    if (conversationId != null) {
      currentEngine = await runGuardedAction<EngineRef?>(
        context,
        event: LogEvents.uiActionFailed,
        within: InteractionBudgets.storage,
        fields: {
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSelectionUnavailable,
          ),
          'operation': LogValue.token('engine_lookup'),
        },
        failureMessage: (l10n) => l10n.enginePickerUnavailable,
        action: () async {
          if (enginePort != null) {
            return enginePort.engineForConversation(conversationId);
          }
          final row = await ref
              .read(conversationRepositoryProvider)
              .getConversation(conversationId);
          if (row == null || row.kind != ConversationKind.local) return null;
          return ByokEngine(
            providerId: row.providerId ?? '',
            modelId: row.modelId ?? '',
          );
        },
      );
      if (!current() || !context.mounted) return;
      if (currentEngine == null) {
        AppLogger.instance.event(
          LogEvents.modelAgentSelectionBlocked,
          fields: {
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
            'operation': LogValue.token('engine_lookup'),
            'errorRuntimeType': LogValue.errorType(
              StateError('engine_missing'),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentSelectionUnavailable,
            ),
          },
        );
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.enginePickerUnavailable,
        );
        return;
      }
    }
    final selectedModel = ref.read(selectedModelProvider);
    final choice = await context.pushRoute<Object>(
      ModelSelectionRoute(
        selectedModelKey: selectedModel?.uniqueKey,
        includeAgents: true,
      ),
    );
    if (!current() || !context.mounted || choice == null) return;
    if (choice is HermesEngine) {
      final watch = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.modelAgentSelectionStarted,
        fields: {'gatewayId': LogValue.ref(LogRef.gateway(choice.gatewayId))},
      );
      final catalog = ref.read(chatEngineCatalogProvider).value;
      final admitted =
          catalog?.state == ChatEngineCatalogState.ready &&
          (catalog?.agents.any(
                (agent) => agent.engine == choice && agent.canCreateDraft,
              ) ??
              false);
      if (enginePort == null || !admitted) {
        AppLogger.instance.event(
          LogEvents.modelAgentSelectionBlocked,
          fields: {
            'gatewayId': LogValue.ref(LogRef.gateway(choice.gatewayId)),
            'errorCode': LogValue.errorCode(
              AppErrorCode.agentSelectionUnavailable,
            ),
            'errorRuntimeType': LogValue.errorType(StateError('admission')),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.enginePickerUnavailable,
        );
        return;
      }
      final draft = await runGuardedAction<EngineDraftResult>(
        context,
        event: LogEvents.modelAgentSelectionFailed,
        within: InteractionBudgets.storage,
        fields: {
          'gatewayId': LogValue.ref(LogRef.gateway(choice.gatewayId)),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentSelectionUnavailable,
          ),
        },
        failureMessage: (l10n) => l10n.conversationListNotConfirmed,
        action: () => selectChatEngine(
          enginePort,
          choice,
          conversationId: conversationId,
          currentEngine: currentEngine,
        ),
      );
      if (!current() || !context.mounted) return;
      if (draft?.agentEngine != null || draft?.conversationId != null) {
        AppLogger.instance.event(
          LogEvents.modelAgentSelectionOk,
          fields: {
            'gatewayId': LogValue.ref(LogRef.gateway(choice.gatewayId)),
            'elapsedMs': LogValue.elapsed(watch.elapsed),
          },
        );
      }
      if (draft?.agentEngine case final engine?) {
        context.goRoute(NewChatRoute(agentEngine: engine));
      } else if (draft?.conversationId case final id?) {
        if (id != conversationId) context.goRoute(ChatRoute(id));
      } else {
        if (draft != null) {
          AppLogger.instance.event(
            LogEvents.modelAgentSelectionBlocked,
            fields: {
              'gatewayId': LogValue.ref(LogRef.gateway(choice.gatewayId)),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentSelectionUnavailable,
              ),
              'errorRuntimeType': LogValue.errorType(StateError('unconfirmed')),
              'elapsedMs': LogValue.elapsed(watch.elapsed),
            },
          );
        }
        AppFeedback.show(
          context,
          message: AppLocalizations.of(context)!.conversationListNotConfirmed,
        );
      }
      return;
    }
    if (choice is! UnifiedModel) return;
    final result = choice;
    int? newConversationId;
    var openNewLocal = false;
    if (currentEngine is HermesEngine) {
      if (enginePort == null) return;
      final draft = await runGuardedAction<EngineDraftResult>(
        context,
        event: LogEvents.uiActionFailed,
        within: InteractionBudgets.storage,
        failureMessage: (l10n) => l10n.conversationListNotConfirmed,
        action: () => selectChatEngine(
          enginePort,
          ByokEngine(providerId: result.provider.name, modelId: result.id),
          conversationId: conversationId,
          currentEngine: currentEngine,
        ),
      );
      if (!current() || !context.mounted) return;
      newConversationId = draft?.conversationId;
      openNewLocal = draft?.useNativeModelSelection == true;
      if (newConversationId == null && !openNewLocal) {
        AppFeedback.show(
          context,
          message: AppLocalizations.of(context)!.conversationListNotConfirmed,
        );
        return;
      }
    } else if (conversationId != null) {
      // Reopening and sending both use this row. Save the pending choice
      // before publishing it; completed answers keep their own model IDs.
      final saved = await runGuardedAction<bool>(
        context,
        event: LogEvents.uiActionFailed,
        within: InteractionBudgets.storage,
        failureMessage: (l10n) => l10n.failedToSave(l10n.selectModel),
        action: () async {
          await ref
              .read(conversationRepositoryProvider)
              .updateLastModel(conversationId, result.id, result.provider.name);
          return true;
        },
      );
      if (saved != true || !current()) return;
      ref.invalidate(conversationProvider(conversationId));
    }
    final changed = result.uniqueKey != ref.read(selectedModelKeyProvider);
    ref.read(selectedModelKeyProvider.notifier).state = result.uniqueKey;
    if (changed) ref.read(modelPillMorphTickProvider.notifier).state++;
    final recentModels = ref.read(recentModelsProvider.notifier);
    final lastUsedModel = ref.read(lastUsedModelProvider.notifier);
    await recentModels.addRecentModel(result.uniqueKey);
    if (!current()) return;
    await lastUsedModel.setLastUsedModel(result.uniqueKey);
    if (current() && context.mounted && openNewLocal) {
      context.goRoute(const NewChatRoute());
    } else if (current() && context.mounted && newConversationId != null) {
      context.goRoute(ChatRoute(newConversationId));
    }
  } finally {
    catalogSubscription.close();
    identitySubscription.close();
    accessSubscription.close();
    if (context.mounted &&
        identical(ref.read(_modelPickerRequestProvider), request)) {
      ref.read(_modelPickerRequestProvider.notifier).state = null;
    }
  }
}

/// Chat chrome sized to keep the model label readable at large text sizes.
///
/// Classic layout: `[back][model chip][project][search][more]`. On a narrow
/// viewport that also shows a project, the model gets its own row so the
/// project name cannot squeeze it to a provider prefix; chats without a
/// project keep the single row.
///
/// The `ChatScreen` host renders this through `PreferredSize` on mobile or
/// a fixed-height `SizedBox` in `desktopEmbedded` mode (chrome owned by the
/// desktop shell).
class ChatAppBar extends ConsumerWidget {
  const ChatAppBar({
    super.key,
    required this.onSearchPressed,
    this.onMenuPressed,
    this.conversationId,
    this.pendingProjectId,
    this.onPendingProjectChanged,
    this.onAgentRunsPressed,
  });

  /// Height required by the scaled model label and its touch target.
  static double preferredHeight(
    BuildContext context, {
    UnifiedModel? selectedModel,
    bool showsProject = false,
  }) {
    final painter = TextPainter(
      text: TextSpan(
        text: _modelDisplayText(context, selectedModel),
        style: _modelLabelStyle(context),
      ),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
    )..layout();
    final height = painter.height + 2 * (_modelChipPadding + AppSpacing.s + 1);
    painter.dispose();
    final minimum = PlatformUI.isDesktop ? 52.0 : 56.0;
    final rowHeight = height < minimum ? minimum : height;
    return _modelOwnsRow(context, selectedModel, showsProject)
        ? rowHeight * 2
        : rowHeight;
  }

  static bool _modelOwnsRow(
    BuildContext context,
    UnifiedModel? selectedModel,
    bool showsProject,
  ) =>
      selectedModel != null &&
      showsProject &&
      MediaQuery.sizeOf(context).width < AppLayout.tabletShortestSide;

  /// Whether the bar shows a project chip, resolved like [build] does.
  static bool showsProjectFor(
    WidgetRef ref, {
    int? conversationId,
    int? pendingProjectId,
  }) {
    final projectId = conversationId == null
        ? pendingProjectId
        : ref.watch(conversationProvider(conversationId)).value?.projectId;
    if (projectId == null) return false;
    return ref.watch(projectByIdProvider(projectId)).value != null;
  }

  /// Null when rendered inside the desktop shell (the shell owns its own
  /// back / sidebar control). Non-null mobile invocations show a back
  /// chevron that pops the route.
  final VoidCallback? onMenuPressed;

  /// Toggles the in-conversation search bar.
  final VoidCallback onSearchPressed;

  /// Current conversation, used by project and run actions.
  final int? conversationId;

  /// Project selected for a brand-new chat before a conversation row exists.
  final int? pendingProjectId;

  /// Updates the pending project on a brand-new chat.
  final ValueChanged<int?>? onPendingProjectChanged;

  /// Opens the current conversation's local agent run history.
  final VoidCallback? onAgentRunsPressed;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final expandSidebar = SidebarExpandScope.of(context);
    final project = _effectiveProject(ref);
    final compact = _modelOwnsRow(
      context,
      ref.watch(selectedModelProvider),
      project != null,
    );
    final activeRunCount = conversationId != null && onAgentRunsPressed != null
        ? ref.watch(agentActiveRunsProvider).value?.length ?? 0
        : 0;
    final verticalPadding = PlatformUI.isDesktop || expandSidebar != null
        ? 6.0
        : 8.0;
    return SafeArea(
      bottom: false,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: context.chroma.chrome,
          border: Border(
            bottom: BorderSide(color: context.chroma.borderSubtle, width: 1),
          ),
        ),
        child: SizedBox(
          height: preferredHeight(
            context,
            selectedModel: ref.watch(selectedModelProvider),
            showsProject: project != null,
          ),
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              onMenuPressed == null ? 16 : 8,
              verticalPadding,
              12,
              verticalPadding,
            ),
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      if (expandSidebar != null) ...[
                        expandSidebar,
                        const SizedBox(width: AppSpacing.xs),
                      ],
                      if (onMenuPressed != null) ...[
                        Interactive(
                          style: InteractiveStyle.iconGhost,
                          onTap: onMenuPressed!,
                          semanticLabel: l10n.back,
                          child: Transform.flip(
                            flipX:
                                Directionality.of(context) == TextDirection.rtl,
                            child: const Icon(AppIcons.arrowBack, size: 20),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.xs),
                      ],
                      Expanded(
                        child: Row(
                          children: [
                            if (!compact)
                              Expanded(
                                child: Align(
                                  alignment: AlignmentDirectional.centerStart,
                                  child: _TopBarModelChip(
                                    conversationId: conversationId,
                                  ),
                                ),
                              ),
                            if (project != null)
                              Flexible(
                                child: _ProjectChip(
                                  project: project,
                                  semanticLabel:
                                      '${conversationId == null ? l10n.changeProject : l10n.projectFiles}: ${project.name}',
                                  onTap: () => conversationId == null
                                      ? _showProjectPicker(
                                          context,
                                          ref,
                                          project.id,
                                        )
                                      : ProjectFilesSheet.show(
                                          context: context,
                                          project: project,
                                        ),
                                ),
                              ),
                          ],
                        ),
                      ),
                      Interactive(
                        style: InteractiveStyle.iconGhost,
                        onTap: onSearchPressed,
                        semanticLabel: l10n.search,
                        child: const Icon(AppIcons.search, size: 20),
                      ),
                      Interactive(
                        style: InteractiveStyle.iconGhost,
                        onTap: () => _showMoreMenu(context, ref, project),
                        semanticLabel: l10n.moreActions,
                        child: Stack(
                          clipBehavior: Clip.none,
                          children: [
                            const Icon(AppIcons.moreVert, size: 20),
                            if (activeRunCount > 0)
                              PositionedDirectional(
                                top: -6,
                                end: -7,
                                child: _AgentRunInboxBadge(
                                  count: activeRunCount,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (compact)
                  Expanded(
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: _TopBarModelChip(
                        ownsRow: true,
                        conversationId: conversationId,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Project? _effectiveProject(WidgetRef ref) {
    final convId = conversationId;
    final projectId = convId == null
        ? pendingProjectId
        : ref.watch(conversationProvider(convId)).value?.projectId;
    if (projectId == null) return null;
    return ref.watch(projectByIdProvider(projectId)).value;
  }

  /// Show the conversation-level action menu.
  Future<void> _showMoreMenu(
    BuildContext context,
    WidgetRef ref,
    Project? project,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final convId = conversationId;
    final hasAgentRuns = convId == null
        ? false
        : await runGuardedAction<bool>(
                context,
                event: LogEvents.uiActionFailed,
                within: InteractionBudgets.storage,
                failureMessage: (l10n) => l10n.agentLogExportFailed,
                action: () => ref.read(agentLogHasRunsProvider(convId))(),
              ) ??
              false;
    if (!context.mounted) return;
    final overlayState = Overlay.of(context);
    if (!overlayState.mounted) return;
    final overlay = overlayState.context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    // Anchor below the top bar with extra breathing room so the popup
    // doesn't appear glued to the AppBar's bottom edge.
    final topBarHeight = preferredHeight(
      context,
      selectedModel: ref.read(selectedModelProvider),
      showsProject: project != null,
    );
    const popupGap = 8.0;
    final topInset = MediaQuery.of(context).padding.top;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final anchorX = rtl ? 0.0 : overlay.size.width;
    final anchorY = topInset + topBarHeight + popupGap;
    final position = RelativeRect.fromLTRB(
      anchorX,
      anchorY,
      anchorX + 1,
      anchorY + 1,
    );
    final selected = await showAppMenu<_TopBarMenuAction>(
      context: context,
      position: position,
      items: [
        if (conversationId != null)
          PopupMenuItem(
            value: _TopBarMenuAction.rename,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.s,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.edit,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Text(
                    l10n.rename,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: context.chroma.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (project != null)
          PopupMenuItem(
            value: _TopBarMenuAction.projectFiles,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.s,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.folderOpenOutlined,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Text(
                    l10n.projectFiles,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: context.chroma.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        PopupMenuItem(
          value: _TopBarMenuAction.attachProject,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.l,
            vertical: AppSpacing.s,
          ),
          child: Row(
            children: [
              Icon(
                AppIcons.folder,
                size: 18,
                color: context.chroma.textSecondary,
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Text(
                  project == null ? l10n.attachProject : l10n.changeProject,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: context.chroma.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
        if (hasAgentRuns)
          PopupMenuItem(
            value: _TopBarMenuAction.exportAgentLog,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.s,
            ),
            child: Text(l10n.agentLogExport, style: AppTypography.controlValue),
          ),
        if (conversationId != null && onAgentRunsPressed != null)
          PopupMenuItem(
            value: _TopBarMenuAction.agentRuns,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.s,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.history,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Text(
                    l10n.agentRunHistoryMenu,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: context.chroma.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        if (conversationId != null)
          PopupMenuItem(
            value: _TopBarMenuAction.agentSettings,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.l,
              vertical: AppSpacing.s,
            ),
            child: Row(
              children: [
                Icon(
                  AppIcons.autoAwesome,
                  size: 18,
                  color: context.chroma.textSecondary,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Text(
                    l10n.agentSettingsMenu,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: context.chroma.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
              ],
            ),
          ),
        PopupMenuItem(
          value: _TopBarMenuAction.systemPrompt,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.l,
            vertical: AppSpacing.s,
          ),
          child: Row(
            children: [
              Icon(
                AppIcons.psychologyOutlined,
                size: 18,
                color: context.chroma.textSecondary,
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Text(
                  l10n.systemPromptLabel,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: context.chroma.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );

    if (!context.mounted) return;
    if (selected == _TopBarMenuAction.rename) {
      await _rename(context, ref);
      return;
    }
    if (selected == _TopBarMenuAction.exportAgentLog) {
      await showAgentLogExportDialog(context, conversationId: conversationId);
      return;
    }
    if (selected == _TopBarMenuAction.agentRuns) {
      onAgentRunsPressed?.call();
      return;
    }
    if (selected == _TopBarMenuAction.projectFiles) {
      if (project != null) {
        await ProjectFilesSheet.show(context: context, project: project);
      }
      return;
    }
    if (selected == _TopBarMenuAction.attachProject) {
      await _showProjectPicker(context, ref, project?.id);
      return;
    }
    if (selected == _TopBarMenuAction.systemPrompt) {
      final convId = conversationId;
      await showSystemPromptSheet(
        context: context,
        conversationId: convId,
        onChanged: () {
          if (convId != null) {
            ref.invalidate(conversationProvider(convId));
          }
        },
      );
      return;
    }
    if (selected == _TopBarMenuAction.agentSettings) {
      await showAgentChatSettingsSheet(
        context: context,
        conversationId: conversationId,
      );
      final convId = conversationId;
      if (convId != null) {
        ref.invalidate(conversationProvider(convId));
      }
    }
  }

  /// Renames this chat with the chat list's dialog. The row is read fresh so
  /// the field starts from the current title, not a cached one.
  Future<void> _rename(BuildContext context, WidgetRef ref) async {
    final convId = conversationId;
    if (convId == null) return;
    final conversation = await runGuardedAction<Conversation?>(
      context,
      event: LogEvents.chatConversationRecordLoadFailed,
      within: InteractionBudgets.storage,
      failureMessage: (l10n) => l10n.unknownError,
      action: () =>
          ref.read(conversationRepositoryProvider).getConversation(convId),
    );
    if (conversation == null || conversation.isDeleted || !context.mounted) {
      return;
    }
    showRenameDialog(context, ref, conversation, AppLocalizations.of(context)!);
  }

  Future<void> _showProjectPicker(
    BuildContext context,
    WidgetRef ref,
    int? selectedProjectId,
  ) async {
    final convId = conversationId;
    await ProjectPickerSheet.show(
      context: context,
      selectedProjectId: selectedProjectId,
      conversationTitle: convId == null
          ? null
          : ref.read(conversationProvider(convId)).asData?.value?.title,
      onSelected: (project) async {
        if (convId == null) {
          if (project != null) {
            await ref.read(projectRepositoryProvider).markOpened(project.id);
          }
          onPendingProjectChanged?.call(project?.id);
        } else {
          // moveChat also clears the legacy folder, so the post-sync
          // folders-to-projects reconcile cannot put the chat back.
          await ref
              .read(runtimeProjectActionsProvider)
              .moveChat(convId, project?.id);
        }
      },
    );
  }
}

/// Compact model picker restored to the classic top-bar position.
class _TopBarModelChip extends ConsumerStatefulWidget {
  const _TopBarModelChip({this.ownsRow = false, this.conversationId});

  /// True when the chip fills its own row under the actions.
  final bool ownsRow;
  final int? conversationId;

  @override
  ConsumerState<_TopBarModelChip> createState() => _TopBarModelChipState();
}

class _TopBarModelChipState extends ConsumerState<_TopBarModelChip>
    with TickerProviderStateMixin {
  late final AnimationController _wipe = AnimationController(
    vsync: this,
    duration: AppMotionFx.pillWipe,
    value: 1,
  );
  late final AnimationController _flash = AnimationController(
    vsync: this,
    duration: AppMotionFx.pillFlash,
  );
  late final Animation<double> _reveal = CurvedAnimation(
    parent: _wipe,
    curve: AppMotion.easeOut,
  );
  late final Animation<double> _flashStrength = TweenSequence<double>([
    TweenSequenceItem(tween: ConstantTween(1), weight: 76),
    TweenSequenceItem(tween: Tween(begin: 1.0, end: 0.0), weight: 24),
  ]).animate(_flash);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _wipe.value = 1;
      _flash.value = 0;
    }
  }

  @override
  void dispose() {
    _wipe.dispose();
    _flash.dispose();
    super.dispose();
  }

  Future<void> _open(BuildContext context, WidgetRef ref) =>
      openChatEnginePicker(context, ref, conversationId: widget.conversationId);

  void _playMorph() {
    if (AppMotion.reduce(context)) return;
    _wipe.value = 0;
    _wipe.forward();
    _flash.forward(from: 0);
  }

  Color _providerColor(BuildContext context, ApiProviderType provider) {
    final chroma = context.chroma;
    return switch (provider) {
      ApiProviderType.openRouter => chroma.pRouter,
      ApiProviderType.openAi => chroma.pOpenAI,
      ApiProviderType.chatGpt => chroma.pOpenAI,
      ApiProviderType.google => chroma.pGoogle,
      ApiProviderType.selfHosted => chroma.pSelf,
    };
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(modelPillMorphTickProvider, (_, _) => _playMorph());
    final l10n = AppLocalizations.of(context)!;
    final selectedModel = ref.watch(selectedModelProvider);
    final providerColor = selectedModel != null
        ? _providerColor(context, selectedModel.provider)
        : context.chroma.textTertiary;
    final agentIdentity = AgentIdentityScope.maybeOf(context);
    final displayText = _modelDisplayText(context, selectedModel);

    return PixelFxAnchor(
      id: PixelFxAnchorId.modelPill,
      child: AnimatedBuilder(
        animation: _flash,
        builder: (context, child) => DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: AppRadius.rPill,
            border: Border.all(
              color: context.chroma.accentBorder.withValues(
                alpha: _flash.value == 0 ? 0 : _flashStrength.value,
              ),
            ),
            boxShadow: _flash.value == 0
                ? null
                : [
                    BoxShadow(
                      color: context.chroma.accentContainer.withValues(
                        alpha: _flashStrength.value,
                      ),
                      spreadRadius: 4,
                    ),
                  ],
          ),
          child: child,
        ),
        child: Semantics(
          button: true,
          label: agentIdentity == null
              ? l10n.chooseModel
              : l10n.chooseAgentOrModel,
          value: agentIdentity?.name ?? displayText,
          child: Interactive(
            style: InteractiveStyle.pill,
            size: widget.ownsRow
                ? Size(
                    double.infinity,
                    ChatAppBar.preferredHeight(
                              context,
                              selectedModel: selectedModel,
                              showsProject: true,
                            ) /
                            2 -
                        AppSpacing.s,
                  )
                : null,
            onTap: () => _open(context, ref),
            borderRadius: AppRadius.rPill,
            padding: const EdgeInsetsDirectional.fromSTEB(
              6,
              _modelChipPadding,
              10,
              _modelChipPadding,
            ),
            child: ExcludeSemantics(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 22,
                    height: 22,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: selectedModel == null
                          ? context.chroma.surfaceRaised
                          : providerColor.withValues(alpha: 0.18),
                      borderRadius: AppRadius.rS,
                    ),
                    child: selectedModel == null
                        ? Icon(
                            AppIcons.cpu,
                            size: 14,
                            color: context.chroma.textTertiary,
                          )
                        : ProviderLogo(
                            modelId: selectedModel.id,
                            size: 14,
                            color: providerColor,
                          ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Flexible(
                    child: AnimatedBuilder(
                      animation: _reveal,
                      builder: (context, _) => ClipRect(
                        clipper: _StartRevealClipper(
                          _reveal.value,
                          Directionality.of(context),
                        ),
                        child: Opacity(
                          opacity: 0.2 + 0.8 * _reveal.value,
                          child: Text.rich(
                            selectedModel == null
                                ? TextSpan(text: l10n.selectModel)
                                : TextSpan(
                                    children: [
                                      TextSpan(text: selectedModel.name),
                                      TextSpan(
                                        text:
                                            ' · ${selectedModel.provider.displayName}',
                                        style: TextStyle(
                                          color: context.chroma.textTertiary,
                                        ),
                                      ),
                                    ],
                                  ),
                            key: const ValueKey('chat-model-label'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: _modelLabelStyle(context),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(
                    AppIcons.expandMore,
                    size: 16,
                    color: context.chroma.textTertiary,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _StartRevealClipper extends CustomClipper<Rect> {
  const _StartRevealClipper(this.fraction, this.direction);

  final double fraction;
  final TextDirection direction;

  @override
  Rect getClip(Size size) => Rect.fromLTWH(
    direction == TextDirection.ltr ? 0 : size.width * (1 - fraction),
    0,
    size.width * fraction,
    size.height,
  );

  @override
  bool shouldReclip(_StartRevealClipper oldClipper) =>
      fraction != oldClipper.fraction || direction != oldClipper.direction;
}

const double _modelChipPadding = 6;

TextStyle _modelLabelStyle(BuildContext context) {
  return AppTypography.controlValue.copyWith(
    fontWeight: MediaQuery.boldTextOf(context)
        ? FontWeight.bold
        : FontWeight.w500,
    color: context.chroma.textPrimary,
  );
}

String _modelDisplayText(BuildContext context, UnifiedModel? model) {
  if (model == null) return AppLocalizations.of(context)!.selectModel;
  return '${model.name} · ${model.provider.displayName}';
}

class _AgentRunInboxBadge extends StatelessWidget {
  const _AgentRunInboxBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final label = count > 99 ? '99+' : '$count';
    return Semantics(
      key: const ValueKey(ScenarioKeys.chatAgentRunInboxBadge),
      container: true,
      child: Container(
        constraints: const BoxConstraints(minWidth: 15, minHeight: 15),
        padding: const EdgeInsets.symmetric(horizontal: 3),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: context.chroma.accent,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: context.chroma.chrome, width: 1.5),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 9,
            fontWeight: FontWeight.w700,
            height: 1,
          ),
        ),
      ),
    );
  }
}

/// Single-action enum for the chat top bar's "more" popup.
enum _TopBarMenuAction {
  rename,
  projectFiles,
  attachProject,
  agentRuns,
  exportAgentLog,
  agentSettings,
  systemPrompt,
}

class _ProjectChip extends StatelessWidget {
  const _ProjectChip({
    required this.project,
    required this.onTap,
    required this.semanticLabel,
  });

  final Project project;
  final VoidCallback onTap;
  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
      child: Interactive(
        style: InteractiveStyle.pill,
        onTap: onTap,
        borderRadius: AppRadius.rPill,
        padding: const EdgeInsetsDirectional.fromSTEB(8, 6, 10, 6),
        semanticLabel: semanticLabel,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              AppIcons.folderOpenOutlined,
              size: 15,
              color: context.chroma.accentInk,
            ),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                project.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
