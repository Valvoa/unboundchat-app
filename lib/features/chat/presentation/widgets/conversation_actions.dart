// SPDX-License-Identifier: MIT
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import 'package:drift/drift.dart' show Variable;
import '../../../../core/database/database_provider.dart';
import '../providers/chat_engine_ports.dart';
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import '../../../hermes/hermes_chat_lifecycle.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/utils/haptic_helper.dart';
import '../../../../core/utils/log_ref.dart';
import '../providers/conversation_list_ports.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../data/providers/chat_service_providers.dart';
import '../../data/providers/conversation_list_provider.dart';
import '../../../hermes/hermes_messenger_provider.dart';
import '../../../hermes/hermes_transcript_export.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/rename_dialog.dart' as shared;
import '../../../../shared/widgets/open_rail/kit/option_card.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../projects/presentation/widgets/runtime_project_move_sheet.dart';
import '../providers/chat_providers.dart';
import 'conversation_tech_info_sheet.dart';
import 'conversation_icon_picker.dart';

/// Resolve the saved route rather than guessing from a chat title or label.
Future<({String agent, bool lastWithoutNew})?> agentDeleteDetails(
  BuildContext context,
  WidgetRef ref,
  int conversationId,
  AppLocalizations l10n, {
  String? fallbackAgent,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final subscription = container.listen(chatEngineCatalogProvider, (_, _) {});
  try {
    return await runGuardedAction(
      context,
      event: LogEvents.chatConversationDeleteConfirmationFailed,
      within: InteractionBudgets.storage,
      failureMessage: (_) => l10n.failedToDeleteConversations,
      action: () async {
        final db = container.read(databaseProvider);
        final catalog = container.read(chatEngineCatalogProvider);
        final catalogFuture = catalog.asData != null
            ? Future.value(catalog.asData!.value)
            : container.read(chatEngineCatalogProvider.future);
        final row = await db
            .customSelect(
              """
SELECT g.gateway_id, g.display_label,
 (SELECT COUNT(*) FROM conversations c2
  JOIN hermes_channel_bindings b2 ON b2.conversation_id=c2.id
  WHERE b2.gateway_account_id=g.id AND c2.is_deleted=0
    AND b2.remote_deleted_at IS NULL
    AND EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id=c2.id AND m.is_deleted=0)) AS chat_count
FROM hermes_channel_bindings b
JOIN hermes_gateway_accounts g ON g.id=b.gateway_account_id
WHERE b.conversation_id=?
""",
              variables: [Variable(conversationId)],
            )
            .getSingleOrNull();
        final agents = (await catalogFuture).agents;
        final id = row?.read<String>('gateway_id');
        final agent = agents.where((a) => a.engine.gatewayId == id).firstOrNull;
        return (
          agent:
              agent?.label ??
              row?.readNullable<String>('display_label') ??
              fallbackAgent ??
              l10n.hermesAgent,
          lastWithoutNew:
              agent != null &&
              !agent.canCreateDraft &&
              row?.read<int>('chat_count') == 1,
        );
      },
    );
  } finally {
    subscription.close();
  }
}

/// Shared deletion copy, retaining the existing warning tone and dialog shell.
class AgentDeleteChatBody extends StatelessWidget {
  const AgentDeleteChatBody({
    required this.agent,
    this.lastWithoutNew = false,
    super.key,
  });
  final String agent;
  final bool lastWithoutNew;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(l10n.agentDeleteChatKeepsAgent(agent)),
        if (lastWithoutNew) ...[
          const SizedBox(height: AppSpacing.m),
          Text(
            l10n.agentDeleteLastChatNoNew(agent),
            style: AppTypography.chatBody.copyWith(
              color: context.chroma.warning,
            ),
          ),
        ],
      ],
    );
  }
}

/// Confirms permanent deletion of a conversation. Returns `true` if the
/// user confirmed; `false` (including dismiss-by-tap-outside) otherwise.
Future<bool> confirmDeleteConversation(
  BuildContext context,
  AppLocalizations l10n, {
  ConversationKind kind = ConversationKind.local,
  String? agentName,
  bool lastWithoutNew = false,
}) async {
  final isHermes = kind == ConversationKind.hermesRelay;
  return await showAppDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(
            isHermes ? l10n.hermesDeleteChatTitle : l10n.deleteConversation,
          ),
          content: isHermes
              ? AgentDeleteChatBody(
                  agent: agentName ?? l10n.hermesAgent,
                  lastWithoutNew: lastWithoutNew,
                )
              : Text(l10n.thisActionCannotBeUndone),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(l10n.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(context, true),
              style: TextButton.styleFrom(
                foregroundColor: context.chroma.danger,
              ),
              child: Text(l10n.delete),
            ),
          ],
        ),
      ) ??
      false;
}

/// Reason-specific guidance after a confirmed delete is refused locally.
String hermesDeleteRefusalMessage(
  AppLocalizations l10n,
  String reason,
  String agent,
) => switch (reason) {
  'conversation_threads_unavailable' => l10n.hermesDeleteUnreachable(agent),
  'conversation_deleting' => l10n.hermesDeleteAlreadyDeleting,
  'conversation_mutation_pending' => l10n.hermesDeleteChangePending,
  _ => '${l10n.hermesProblemUnavailable} ${l10n.hermesRefreshToLoadAgents}',
};

/// Keeps confirmation feedback tied to the owner through ordinary navigation.
final class HermesDeleteFeedback {
  HermesDeleteFeedback(BuildContext context, this.container)
    : _messenger = ScaffoldMessenger.maybeOf(context),
      _navigator = Navigator.of(context, rootNavigator: true),
      _identity = container.read(localDataIdentityProvider),
      _barrier = container.read(localDataWorkAdmissionBarrierProvider) {
    _generation = _barrier.graphGeneration;
  }

  final ProviderContainer container;
  final ScaffoldMessengerState? _messenger;
  final NavigatorState _navigator;
  final LocalDataIdentity _identity;
  final LocalDataWorkAdmissionBarrier _barrier;
  late final int _generation;

  BuildContext? get context {
    if (!_navigator.mounted ||
        !_barrier.isCurrentGeneration(_identity, _generation) ||
        container.read(localDataIdentityProvider) != _identity ||
        container.read(localDataPartitionAccessProvider) !=
            LocalDataPartitionAccess.ready) {
      return null;
    }
    // AppFeedback looks up the messenger from below its inherited scope.
    final context = _navigator.context;
    return _messenger?.mounted == true &&
            identical(ScaffoldMessenger.maybeOf(context), _messenger)
        ? context
        : null;
  }

  void showFailure({
    required String? reason,
    required String? agent,
    required VoidCallback retry,
    required String Function(AppLocalizations) fallback,
  }) {
    final host = context;
    if (host == null) return;
    final l10n = AppLocalizations.of(host)!;
    final message = reason == null
        ? fallback(l10n)
        : hermesDeleteRefusalMessage(l10n, reason, agent ?? l10n.hermesAgent);
    switch (reason) {
      case 'conversation_deleting':
      case 'conversation_mutation_pending':
        AppFeedback.info(host, message);
      case 'conversation_threads_unavailable':
        AppFeedback.error(
          host,
          message,
          actionLabel: l10n.retry,
          onAction: retry,
        );
      default:
        AppFeedback.error(host, message);
    }
  }
}

/// Deletes a conversation via the kind-aware command seam after confirmation.
Future<void> deleteConversation(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation,
  AppLocalizations l10n,
) async {
  final hermes = conversation.kind == ConversationKind.hermesRelay;
  final performDelete = _captureConversationDelete(context, conversation, l10n);
  final details = hermes
      ? await agentDeleteDetails(context, ref, conversation.id, l10n)
      : null;
  if (hermes && details == null && context.mounted) return;
  await performDelete(details?.agent);
}

Future<void> Function(String?) _captureConversationDelete(
  BuildContext context,
  Conversation conversation,
  AppLocalizations l10n,
) {
  final hermes = conversation.kind == ConversationKind.hermesRelay;
  final feedbackContext = Scaffold.maybeOf(context)?.context ?? context;
  final container = ProviderScope.containerOf(context, listen: false);
  final identity = container.read(localDataIdentityProvider);
  final barrier = container.read(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.graphGeneration;
  final inputAllowed = LockOverlay.captureInputAdmission(feedbackContext);
  final route = ModalRoute.of(feedbackContext);
  final feedback = hermes
      ? HermesDeleteFeedback(feedbackContext, container)
      : null;
  Future<void> performDelete(String? agent) async {
    final host = feedback == null ? feedbackContext : feedback.context;
    if (host == null || !host.mounted) return;
    if (hermes &&
        container
            .read(conversationDeletePhasesProvider)
            .containsKey(conversation.id)) {
      return;
    }

    String? reason;
    var cancelled = false;
    final fields = {
      'conversationId': LogValue.ref(LogRef.rowId(conversation.id)),
      'errorCode': LogValue.errorCode(AppErrorCode.hermesDeleteLocalFailed),
    };
    final deleted = await runGuardedAction<bool>(
      host,
      event: LogEvents.chatConversationDeleteFailed,
      fields: fields,
      within: InteractionBudgets.longOperation,
      silent: hermes,
      failureMessage: (l10n) => l10n.failedToDeleteConversations,
      action: () async {
        try {
          await container
              .read(conversationCommandsProvider)
              .delete(conversation.id, kind: conversation.kind);
          return true;
        } on AsyncOperationCancelledException {
          cancelled = true;
          rethrow;
        } on HermesConversationDeleteException catch (error) {
          reason = error.reason;
          if (error.reason case final refusal?) {
            fields['reason'] = LogValue.token(refusal);
          }
          fields['errorCode'] = LogValue.errorCode(error.errorCode);
          if (error.stage case final stage?) {
            fields['stage'] = LogValue.token(stage.token);
          }
          if (error.routeCondition case final condition?) {
            fields['routeCondition'] = LogValue.token(condition.token);
          }
          rethrow;
        }
      },
    );
    if (cancelled) return;
    if (deleted != true) {
      feedback?.showFailure(
        reason: reason,
        agent: agent,
        retry: () => performDelete(agent),
        fallback: (l10n) => l10n.failedToDeleteConversations,
      );
      return;
    }
    if (feedbackContext.mounted &&
        inputAllowed() &&
        (route?.isCurrent ?? true) &&
        barrier.isCurrentGeneration(identity, generation) &&
        container.read(localDataIdentityProvider) == identity &&
        container.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready) {
      AppFeedback.success(
        feedbackContext,
        hermes
            ? l10n.agentChatDeleted(agent ?? l10n.hermesAgent)
            : l10n.conversationDeleted,
      );
    }
  }

  return (agent) {
    HapticHelper.heavy();
    return performDelete(agent);
  };
}

/// One bookmark command shared by the menu and conversation swipe action.
Future<void> toggleConversationBookmark(
  WidgetRef ref,
  Conversation conversation,
) => ref
    .read(conversationCommandsProvider)
    .setBookmarked(
      conversation.id,
      bookmarked: !conversation.isBookmarked,
      kind: conversation.kind,
    );

/// Shows the long-press / right-click context menu for a conversation row.
/// Routes the selection to the corresponding action dialog.
void showConversationContextMenu(
  BuildContext context,
  WidgetRef ref,
  Offset position,
  Conversation conversation,
  AppLocalizations l10n,
) {
  showAppMenu<String>(
    context: context,
    position: RelativeRect.fromLTRB(
      position.dx,
      position.dy,
      position.dx + 1,
      position.dy + 1,
    ),
    items: _buildConversationMenuItems(context, conversation, l10n),
  ).then(
    (value) {
      if (value == null || !context.mounted) return;
      _handleMenuAction(context, ref, value, conversation, l10n);
    },
    onError: (Object error, StackTrace stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatConversationMenuFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        AppFeedback.error(context, l10n.error(l10n.unknownError));
      }
    },
  );
}

/// Shows the export-format picker for a conversation.
void showExportOptions(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation,
  AppLocalizations l10n,
) {
  final isHermes = conversation.kind == ConversationKind.hermesRelay;
  // JSON would invite a structured dump of relay-shaped fields and PDF needs
  // its own renderer, so a Hermes chat is offered the two text formats only.
  final formats = isHermes
      ? const [ExportFormat.markdown, ExportFormat.plainText]
      : ExportFormat.values;
  var selectedFormat = ExportFormat.markdown;

  Future<void> export(BuildContext dialogContext) async {
    Navigator.pop(dialogContext);
    try {
      final savedPath = isHermes
          ? await _shareHermesTranscript(ref, conversation, selectedFormat)
          : await ref
                .read(exportServiceProvider)
                .shareConversation(conversation, selectedFormat);
      if (context.mounted && savedPath != null) {
        AppFeedback.success(context, l10n.fileSaved);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.chatConversationExportFailed,
        error: error,
        stackTrace: stackTrace,
      );
      if (context.mounted) {
        AppFeedback.error(context, l10n.exportFailed2(l10n.unknownError));
      }
    }
  }

  Widget buildExportList(BuildContext dialogContext) => StatefulBuilder(
    builder: (dialogContext, setPickerState) => SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!PlatformUI.isDesktop) ...[
            Text(
              l10n.exportFormat,
              style: Theme.of(dialogContext).textTheme.titleMedium,
            ),
            const SizedBox(height: AppSpacing.m),
          ],
          Text(
            conversation.title,
            style: AppTypography.supporting.copyWith(
              color: dialogContext.chroma.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.l),
          for (final format in formats) ...[
            OptionCard(
              icon: _getFormatIcon(format),
              title: format.getDisplayName(l10n),
              description: format.getDescription(l10n),
              selected: selectedFormat == format,
              onTap: () => setPickerState(() => selectedFormat = format),
            ),
            const SizedBox(height: AppSpacing.s),
          ],
          const SizedBox(height: AppSpacing.m),
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: CtaButton(
              label: l10n.export,
              onPressed: () => export(dialogContext),
            ),
          ),
        ],
      ),
    ),
  );

  if (PlatformUI.isDesktop) {
    showAppDialog(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Row(
          children: [
            Expanded(child: Text(l10n.exportFormat)),
            IconButton(
              icon: const Icon(AppIcons.close, size: 20),
              onPressed: () => Navigator.pop(dialogContext),
              style: IconButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: const Size(32, 32),
              ),
            ),
          ],
        ),
        children: [buildExportList(dialogContext)],
      ),
    );
  } else {
    showAppSheet(
      context: context,
      isScrollControlled: true,
      builder: (dialogContext) =>
          SafeArea(child: buildExportList(dialogContext)),
    );
  }
}

/// Shows the inline rename dialog. Saves on tap-save (no-op for empty
/// trimmed input).
void showRenameDialog(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation,
  AppLocalizations l10n,
) {
  shared
      .showRenameDialog(
        context,
        title: l10n.renameConversation,
        initial: conversation.title,
      )
      .then((newTitle) {
        if (newTitle == null || newTitle.isEmpty || !context.mounted) return;
        runDetachedAction(
          event: LogEvents.chatConversationRenameFailed,
          fields: {
            'conversationId': LogValue.count(conversation.id),
            if (conversation.kind == ConversationKind.hermesRelay)
              'errorCode': LogValue.errorCode(
                AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
              ),
          },
          within: conversation.kind == ConversationKind.hermesRelay
              ? InteractionBudgets.network
              : InteractionBudgets.storage,
          action: () => _runRepositoryAction(
            context,
            failureMessage: conversation.kind == ConversationKind.hermesRelay
                ? l10n.agentProblemUnavailable(
                    AgentIdentityScope.maybeOf(context)?.name ??
                        ref
                            .read(
                              hermesConversationEngineLabelProvider(
                                conversation.id,
                              ),
                            )
                            .value ??
                        l10n.hermesAgents,
                  )
                : l10n.failedToSave(l10n.unknownError),
            action: () => ref
                .read(conversationCommandsProvider)
                .rename(conversation.id, newTitle, kind: conversation.kind),
          ),
        );
      });
}

/// Shows technical info (model, sync IDs, etc.) for a conversation. Routes
/// to a centered dialog on desktop and a bottom sheet on mobile.
void showTechnicalInfo(BuildContext context, Conversation conversation) {
  if (PlatformUI.isDesktop) {
    showAppDialog(
      context: context,
      builder: (context) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500, maxHeight: 600),
          child: ConversationTechInfoSheet(
            conversationId: conversation.id,
            showCloseButton: true,
          ),
        ),
      ),
    );
  } else {
    showAppSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showGrabHandle: false,
      builder: (context) =>
          ConversationTechInfoSheet(conversationId: conversation.id),
    );
  }
}

/// Opens the icon picker from any local conversation row's context menu.
void showConversationIconPicker(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation,
) {
  final repository = ref.read(conversationRepositoryProvider);
  Widget picker(BuildContext pickerContext) => ConversationIconPicker(
    conversation: conversation,
    onSelected: (icon) async =>
        await runGuardedAction<bool>(
          pickerContext,
          event: LogEvents.chatConversationMenuFailed,
          within: InteractionBudgets.storage,
          failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
          action: () async {
            await repository.updateIcon(conversation.id, icon);
            return true;
          },
        ) ??
        false,
  );
  if (PlatformUI.isDesktop) {
    showAppDialog(
      context: context,
      maxWidth: AppLayout.sheetMaxWidth,
      builder: picker,
    );
  } else {
    showAppSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (context) => SafeArea(child: picker(context)),
    );
  }
}

List<PopupMenuEntry<String>> _buildConversationMenuItems(
  BuildContext context,
  Conversation conversation,
  AppLocalizations l10n,
) {
  final rename = PopupMenuItem<String>(
    value: 'rename',
    child: Row(
      children: [
        const Icon(AppIcons.edit, size: 20),
        const SizedBox(width: 12),
        Expanded(child: Text(l10n.rename)),
      ],
    ),
  );
  final delete = PopupMenuItem<String>(
    value: 'delete',
    child: Row(
      children: [
        Icon(AppIcons.delete, size: 20, color: context.chroma.danger),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            l10n.delete,
            style: TextStyle(color: context.chroma.danger),
          ),
        ),
      ],
    ),
  );
  final bookmark = PopupMenuItem<String>(
    value: 'bookmark',
    child: Row(
      children: [
        Icon(
          conversation.isBookmarked ? AppIcons.star : AppIcons.starBorder,
          size: 20,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            conversation.isBookmarked ? l10n.removeBookmark : l10n.addBookmark,
          ),
        ),
      ],
    ),
  );
  final move = PopupMenuItem<String>(
    value: 'move',
    child: Row(
      children: [
        const Icon(AppIcons.driveFileMove, size: 20),
        const SizedBox(width: 12),
        Expanded(child: Text(l10n.runtimeProjectsMoveChat)),
      ],
    ),
  );
  final export = PopupMenuItem<String>(
    value: 'export',
    child: Row(
      children: [
        const Icon(AppIcons.share, size: 20),
        const SizedBox(width: 12),
        Expanded(child: Text(l10n.export)),
      ],
    ),
  );
  // Bookmarks and folders are device-local preferences, so Hermes rows get
  // them. Hermes export produces a privacy-safe transcript; technical info
  // stays hidden because it is a local-AI surface.
  if (conversation.kind == ConversationKind.hermesRelay) {
    // Projects are local-only, so a relay chat has nothing to move into.
    return [bookmark, rename, export, const PopupMenuDivider(), delete];
  }

  return [
    bookmark,
    rename,
    PopupMenuItem<String>(
      value: 'change_icon',
      child: Row(
        children: [
          const Icon(AppIcons.image, size: 20),
          const SizedBox(width: AppSpacing.m),
          Expanded(child: Text(l10n.conversationChangeIcon)),
        ],
      ),
    ),
    move,
    export,
    PopupMenuItem(
      value: 'info',
      child: Row(
        children: [
          const Icon(AppIcons.infoOutline, size: 20),
          const SizedBox(width: 12),
          Expanded(child: Text(l10n.technicalInfo)),
        ],
      ),
    ),
    const PopupMenuDivider(),
    delete,
  ];
}

void _handleMenuAction(
  BuildContext context,
  WidgetRef ref,
  String action,
  Conversation conversation,
  AppLocalizations l10n,
) {
  const hermesActions = {'bookmark', 'rename', 'move', 'export', 'delete'};
  if (conversation.kind == ConversationKind.hermesRelay &&
      !hermesActions.contains(action)) {
    return;
  }
  switch (action) {
    case 'bookmark':
      runDetachedAction(
        event: LogEvents.chatConversationBookmarkFailed,
        within: InteractionBudgets.storage,
        action: () => _runRepositoryAction(
          context,
          failureMessage: l10n.failedToSave(l10n.unknownError),
          action: () => toggleConversationBookmark(ref, conversation),
        ),
      );
      break;
    case 'rename':
      showRenameDialog(context, ref, conversation, l10n);
      break;
    case 'change_icon':
      showConversationIconPicker(context, ref, conversation);
      break;
    case 'move':
      showMoveToProjectSheet(context, ref, conversation);
      break;
    case 'export':
      showExportOptions(context, ref, conversation, l10n);
      break;
    case 'info':
      showTechnicalInfo(context, conversation);
      break;
    case 'delete':
      () async {
        final hermes = conversation.kind == ConversationKind.hermesRelay;
        final details = hermes
            ? await agentDeleteDetails(context, ref, conversation.id, l10n)
            : null;
        if (!context.mounted || (hermes && details == null)) return;
        final performDelete = _captureConversationDelete(
          context,
          conversation,
          l10n,
        );
        final confirmed = await confirmDeleteConversation(
          context,
          l10n,
          kind: conversation.kind,
          agentName: details?.agent,
          lastWithoutNew: details?.lastWithoutNew ?? false,
        );
        if (!confirmed || (!hermes && !context.mounted)) return;
        runDetachedAction(
          event: LogEvents.chatConversationDeleteFailed,
          within: hermes
              ? InteractionBudgets.longOperation
              : InteractionBudgets.storage,
          action: () => _runRepositoryAction(
            context,
            failureMessage: l10n.failedToDeleteConversations,
            action: () => performDelete(details?.agent),
          ),
        );
      }().then(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            LogEvents.chatConversationDeleteConfirmationFailed,
            error: error,
            stackTrace: stackTrace,
          );
          if (context.mounted) {
            AppFeedback.error(context, l10n.error(l10n.unknownError));
          }
        },
      );
      break;
  }
}

Future<void> _runRepositoryAction(
  BuildContext context, {
  required String failureMessage,
  required Future<void> Function() action,
}) async {
  try {
    await action();
  } catch (error) {
    if (context.mounted) {
      AppFeedback.error(context, failureMessage);
    }
    rethrow;
  }
}

/// Renders a Hermes transcript and publishes it through the generic
/// text-document seam. The reader keeps media bytes, file names, digests and
/// relay identifiers out of the content, and nothing here is ever logged.
Future<String?> _shareHermesTranscript(
  WidgetRef ref,
  Conversation conversation,
  ExportFormat format,
) async {
  final transcript = await ref
      .read(hermesTranscriptExportReaderProvider)
      .readTranscript(conversation.id);
  final content = format == ExportFormat.markdown
      ? renderHermesTranscriptMarkdown(transcript)
      : renderHermesTranscriptPlainText(transcript);
  return ref
      .read(exportServiceProvider)
      .shareTextDocument(
        content: content,
        format: format,
        fileNameSeed: conversation.title,
        subject: conversation.title,
      );
}

IconData _getFormatIcon(ExportFormat format) {
  switch (format) {
    case ExportFormat.json:
      return AppIcons.dataObject;
    case ExportFormat.markdown:
      return AppIcons.exportMarkdown;
    case ExportFormat.plainText:
      return AppIcons.exportPlainText;
    case ExportFormat.pdf:
      return AppIcons.picturePdf;
  }
}
