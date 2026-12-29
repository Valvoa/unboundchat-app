// SPDX-License-Identifier: MIT
import '../../../hermes/hermes_conversation_previews.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/spacing.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/lock_overlay.dart';
import '../../../projects/presentation/widgets/runtime_project_move_sheet.dart';
import '../../domain/conversation_families.dart';
import '../../domain/conversation_list_item.dart';
import '../providers/conversation_list_ports.dart';
import 'conversation_actions.dart';
import 'conversation_icon.dart';
import 'conversation_agent_badge.dart';
import 'conversation_family_rows.dart';
import 'conversation_list_item_row.dart';

/// Shared action owner for the phone list and desktop sidebar.
class ProjectedConversationRow extends ConsumerWidget {
  const ProjectedConversationRow({
    super.key,
    required this.item,
    required this.now,
    required this.onTap,
    this.metadata,
    this.selected = false,
    this.dense = false,
    this.role = const ConversationFamilyNone(),
  });
  final ConversationListItem item;
  final Conversation? metadata;
  final DateTime now;
  final VoidCallback onTap;
  final bool selected;
  final bool dense;

  /// Its place among agent threads; actions are the same for every role.
  final ConversationFamilyRole role;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final id = item.localConversationId;
    final phase = ref.watch(
      conversationDeletePhasesProvider.select((phases) => phases[id]),
    );
    final busy = ref.watch(
      conversationListBusyProvider.select((busy) => busy[id]),
    );
    return ConversationListItemRow(
      item: item,
      displayTitle: switch (role) {
        ConversationFamilyThread(dateTitle: true) =>
          conversationThreadDateTitle(context, item.createdAt),
        _ => null,
      },
      familySemantic: _familySemantic(AppLocalizations.of(context)!),
      importedSource: item.kind == ConversationKind.hermesRelay
          ? (ref
                .watch(hermesConversationImportedSourcesProvider)
                .value?[item.localConversationId])
          : null,
      dense: dense,
      now: now,
      onTap: onTap,
      selected: selected,
      bookmarked: metadata?.isBookmarked ?? false,
      leading: role is ConversationFamilyThread
          ? ConversationThreadLeading(dense: dense)
          : ConversationIconTile(raw: metadata?.emoji, size: dense ? 32 : 40),
      agentBadge: role is ConversationFamilyFlatThread
          ? const ConversationThreadMarker()
          : item.kind == ConversationKind.local && metadata?.isAgentic == true
          ? ConversationAgentBadge(compact: dense)
          : null,
      mutationStatus: item.kind == ConversationKind.hermesRelay
          ? switch (ref
                .watch(
                  conversationListMutationOutcomeProvider(
                    item.localConversationId,
                  ),
                )
                .value) {
              ConversationMutationOutcome.unknown => AppLocalizations.of(
                context,
              )!.conversationListNotConfirmed,
              ConversationMutationOutcome.rejected => AppLocalizations.of(
                context,
              )!.hermesControlFailed,
              _ => null,
            }
          : null,
      allowPendingDelete:
          item.kind == ConversationKind.hermesRelay &&
          item.pendingMutation != null &&
          busy == null &&
          phase == null,
      pendingMutation: phase == null
          ? busy
          : ConversationListPendingMutation.delete,
      onActions: () => _menu(context, ref),
      onContextMenu: (position) => _menu(context, ref, position),
      onBookmark: metadata == null ? null : () => _bookmark(context, ref),
      onDelete: () => _delete(context, ref),
    );
  }

  String? _familySemantic(AppLocalizations l10n) => switch (role) {
    ConversationFamilyNone() => null,
    ConversationFamilyParent(:final threadCount) =>
      l10n.conversationListParentThreadsSemantic(threadCount),
    ConversationFamilyThread(:final parentTitle) =>
      l10n.conversationListThreadSemantic(
        parentTitle.trim().isEmpty ? l10n.untitled : parentTitle,
      ),
    ConversationFamilyFlatThread() => l10n.conversationListThreadMarker,
  };

  bool _busy(WidgetRef ref) => item.pendingMutation != null || _deleteBusy(ref);

  bool _deleteBusy(WidgetRef ref) =>
      ref
          .read(conversationListBusyProvider)
          .containsKey(item.localConversationId) ||
      ref
          .read(conversationDeletePhasesProvider)
          .containsKey(item.localConversationId);

  bool Function() _capture(BuildContext context, WidgetRef ref) {
    final container = ProviderScope.containerOf(context, listen: false);
    final identity = ref.read(localDataIdentityProvider);
    final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
    final generation = barrier.graphGeneration;
    final inputAllowed = LockOverlay.captureInputAdmission(context);
    final route = ModalRoute.of(context);
    return () =>
        context.mounted &&
        inputAllowed() &&
        (route?.isCurrent ?? true) &&
        barrier.isCurrentGeneration(identity, generation) &&
        container.read(localDataIdentityProvider) == identity &&
        container.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready;
  }

  Future<void> _menu(
    BuildContext context,
    WidgetRef ref, [
    Offset? position,
  ]) async {
    if (_deleteBusy(ref)) return;
    final deleteOnly = _busy(ref);
    final current = _capture(context, ref);
    final l10n = AppLocalizations.of(context)!;
    final box = context.findRenderObject() as RenderBox?;
    final anchor = position ?? box?.localToGlobal(Offset.zero) ?? Offset.zero;
    final entries = <String, (String, IconData)>{
      if (!deleteOnly) ...{
        if (metadata != null)
          'bookmark': (
            metadata!.isBookmarked ? l10n.removeBookmark : l10n.addBookmark,
            AppIcons.starBorder,
          ),
        'rename': (l10n.rename, AppIcons.edit),
        if (item.kind == ConversationKind.local)
          'archive': (
            item.archived
                ? l10n.conversationListUnarchive
                : l10n.conversationListArchive,
            AppIcons.history,
          ),
        if (metadata != null) ...{
          if (item.kind == ConversationKind.local)
            'icon': (l10n.conversationChangeIcon, AppIcons.image),
          if (item.kind == ConversationKind.local)
            'move': (l10n.runtimeProjectsMoveChat, AppIcons.driveFileMove),
          'export': (l10n.export, AppIcons.share),
          if (item.kind == ConversationKind.local)
            'info': (l10n.technicalInfo, AppIcons.infoOutline),
        },
      },
      'delete': (l10n.delete, AppIcons.delete),
    };
    final action = await showAppMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        anchor.dx,
        anchor.dy,
        anchor.dx + 1,
        anchor.dy + 1,
      ),
      items: [
        for (final entry in entries.entries) ...[
          if (entry.key == 'delete' && entries.length > 1)
            const PopupMenuDivider(),
          PopupMenuItem<String>(
            value: entry.key,
            child: Row(
              children: [
                Icon(
                  entry.value.$2,
                  size: 20,
                  color: entry.key == 'delete' ? context.chroma.danger : null,
                ),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Text(
                    entry.value.$1,
                    style: entry.key == 'delete'
                        ? AppTypography.rowTitle.copyWith(
                            color: context.chroma.danger,
                          )
                        : null,
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
    if (!current() ||
        !context.mounted ||
        (action == 'delete' ? _deleteBusy(ref) : _busy(ref))) {
      return;
    }
    switch (action) {
      case 'archive':
        await _archive(context, ref);
      case 'rename':
        await _rename(context, ref);
      case 'delete':
        await _delete(context, ref);
      case 'bookmark':
        await _bookmark(context, ref);
      case 'move':
        await showMoveToProjectSheet(context, ref, metadata!);
      case 'export':
        showExportOptions(context, ref, metadata!, l10n);
      case 'info':
        showTechnicalInfo(context, metadata!);
      case 'icon':
        showConversationIconPicker(context, ref, metadata!);
    }
  }

  Future<void> _bookmark(BuildContext context, WidgetRef ref) async {
    if (metadata == null || _busy(ref) || !_capture(context, ref)()) return;
    await runGuardedAction<void>(
      context,
      event: LogEvents.chatConversationBookmarkFailed,
      failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
      action: () => toggleConversationBookmark(ref, metadata!),
    );
  }

  Future<void> _archive(BuildContext context, WidgetRef ref) async {
    if (_busy(ref) || !_capture(context, ref)()) return;
    await _write(
      context,
      ref,
      (port) => port.setArchived(item.localConversationId, !item.archived),
    );
  }

  Future<void> _rename(BuildContext context, WidgetRef ref) async {
    if (_busy(ref)) return;
    final current = _capture(context, ref);
    var draft = item.title;
    final l10n = AppLocalizations.of(context)!;
    final title = await showAppDialog<String>(
      context: context,
      builder: (context) => AppDialog(
        title: l10n.renameConversation,
        body: TextFormField(
          initialValue: draft,
          autofocus: true,
          onChanged: (value) => draft = value,
          maxLength: item.kind == ConversationKind.hermesRelay ? 120 : 255,
          decoration: InputDecoration(labelText: l10n.enterNewTitle),
          onFieldSubmitted: (text) {
            if (text.trim().isNotEmpty) Navigator.pop(context, text.trim());
          },
        ),
        actions: [
          AppDialogButton(
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(context),
            label: l10n.cancel,
          ),
          AppDialogButton(
            onPressed: () {
              final text = draft.trim();
              if (text.isNotEmpty) Navigator.pop(context, text);
            },
            label: l10n.save,
          ),
        ],
      ),
    );
    if (!current() || !context.mounted || title == null || _busy(ref)) return;
    if (title.contains('\n') || title.contains('\r')) {
      AppFeedback.error(context, l10n.failedToSave(l10n.rename));
      return;
    }
    await _write(
      context,
      ref,
      (port) => port.rename(item.localConversationId, title),
      mutation: ConversationListPendingMutation.rename,
    );
  }

  Future<void> _delete(BuildContext context, WidgetRef ref) async {
    if (_deleteBusy(ref)) return;
    final current = _capture(context, ref);
    final l10n = AppLocalizations.of(context)!;
    final details = item.kind == ConversationKind.hermesRelay
        ? await agentDeleteDetails(
            context,
            ref,
            item.localConversationId,
            l10n,
            fallbackAgent: item.engineLabel,
          )
        : null;
    if (!current() ||
        !context.mounted ||
        (item.kind == ConversationKind.hermesRelay && details == null)) {
      return;
    }
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AppDialog(
        title: item.kind == ConversationKind.hermesRelay
            ? l10n.hermesDeleteChatTitle
            : l10n.deleteConversation,
        body: details != null
            ? AgentDeleteChatBody(
                agent: details.agent,
                lastWithoutNew: details.lastWithoutNew,
              )
            : Text(l10n.thisActionCannotBeUndone),
        actions: [
          AppDialogButton(
            variant: AppDialogButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
            label: l10n.cancel,
          ),
          AppDialogButton(
            variant: AppDialogButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, true),
            label: l10n.delete,
          ),
        ],
      ),
    );
    if (!current() ||
        !context.mounted ||
        confirmed != true ||
        _deleteBusy(ref)) {
      return;
    }
    await _write(
      context,
      ref,
      (port) => port.delete(item.localConversationId),
      mutation: ConversationListPendingMutation.delete,
      deletedAgent: details?.agent,
    );
  }

  Future<void> _write(
    BuildContext context,
    WidgetRef ref,
    Future<ConversationMutationOutcome> Function(ConversationListPort) action, {
    ConversationListPendingMutation? mutation,
    String? deletedAgent,
  }) async {
    final feedbackContext = Scaffold.maybeOf(context)?.context ?? context;
    final current = _capture(feedbackContext, ref);
    if (!current()) return;
    final container = ProviderScope.containerOf(context, listen: false);
    final isDelete = mutation == ConversationListPendingMutation.delete;
    final hermes = isDelete && item.kind == ConversationKind.hermesRelay;
    final feedback = hermes
        ? HermesDeleteFeedback(feedbackContext, container)
        : null;

    Future<void> submit() => _writeFromOwner(
      feedbackContext,
      container,
      current,
      action,
      submit,
      mutation: mutation,
      deletedAgent: deletedAgent,
      feedback: feedback,
    );
    await submit();
  }

  Future<void> _writeFromOwner(
    BuildContext feedbackContext,
    ProviderContainer container,
    bool Function() current,
    Future<ConversationMutationOutcome> Function(ConversationListPort) action,
    VoidCallback retry, {
    ConversationListPendingMutation? mutation,
    String? deletedAgent,
    HermesDeleteFeedback? feedback,
  }) async {
    final id = item.localConversationId;
    final isDelete = mutation == ConversationListPendingMutation.delete;
    final hermes = feedback != null;
    final host = feedback == null ? feedbackContext : feedback.context;
    if (host == null || !host.mounted || (feedback == null && !current())) {
      return;
    }
    if (hermes &&
        container.read(conversationDeletePhasesProvider).containsKey(id)) {
      return;
    }
    final port = container.read(conversationListPortProvider);
    final l10n = AppLocalizations.of(host)!;
    if (port == null) {
      if (isDelete) {
        reportActionFailure(
          event: LogEvents.chatConversationDeleteFailed,
          errorCode: AppErrorCode.conversationListRowInvalid,
          error: StateError('conversation_delete_port_unavailable'),
          stackTrace: StackTrace.current,
          fields: {'conversationId': LogValue.ref(LogRef.rowId(id))},
        );
      }
      AppFeedback.error(host, l10n.enginePickerUnavailable);
      return;
    }
    final busy = container.read(conversationListBusyProvider.notifier);
    final lease = mutation == null ? null : busy.begin(id, mutation);
    if (mutation != null && lease == null) return;
    final busySubscription = lease == null
        ? null
        : container.listen(conversationListBusyProvider, (_, _) {});
    var confirmedFailure = false;
    var cancelled = false;
    final fields = <String, LogValue>{
      if (isDelete)
        'errorCode': LogValue.errorCode(
          AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
        ),
    };
    final result = await runGuardedAction<ConversationMutationOutcome>(
      host,
      event: isDelete
          ? LogEvents.chatConversationDeleteFailed
          : LogEvents.uiActionFailed,
      fields: fields,
      within: hermes
          ? InteractionBudgets.longOperation
          : InteractionBudgets.network,
      silent: true,
      action: () async {
        try {
          return await action(port);
        } on AsyncOperationCancelledException {
          cancelled = true;
          confirmedFailure = true;
          rethrow;
        } on Object catch (error) {
          confirmedFailure = isDelete && !asyncFailureIsTimeout(error);
          if (confirmedFailure) {
            fields['errorCode'] = LogValue.errorCode(
              AppErrorCode.hermesDeleteLocalFailed,
            );
          }
          // The guarded action records the terminal failure.
          rethrow;
        }
      },
    );
    final outcome =
        result ??
        (confirmedFailure
            ? ConversationMutationOutcome.rejected
            : ConversationMutationOutcome.unknown);
    if (lease != null) busy.settle(id, outcome, lease);
    busySubscription?.close();
    if (cancelled) return;
    if (outcome == ConversationMutationOutcome.rejected) {
      final reason = isDelete && port is ConversationDeleteFailurePort
          ? (port as ConversationDeleteFailurePort).deleteFailureReason(id)
          : null;
      if (isDelete && result != null && reason == null) {
        _reportDeleteRejection(id);
      }
      String fallback(AppLocalizations l10n) => confirmedFailure
          ? l10n.failedToDeleteConversations
          : l10n.failedToSave(l10n.unknownError);
      if (feedback != null) {
        feedback.showFailure(
          reason: reason,
          agent: deletedAgent ?? item.engineLabel,
          retry: retry,
          fallback: fallback,
        );
      } else if (feedbackContext.mounted && current()) {
        AppFeedback.error(feedbackContext, fallback(l10n));
      }
      return;
    }
    _showWriteResult(
      feedbackContext.mounted ? feedbackContext : null,
      current,
      outcome,
      isDelete: isDelete,
      feedback: feedback,
      deletedAgent: deletedAgent,
    );
  }

  void _showWriteResult(
    BuildContext? feedbackContext,
    bool Function() current,
    ConversationMutationOutcome outcome, {
    required bool isDelete,
    HermesDeleteFeedback? feedback,
    String? deletedAgent,
  }) {
    if (outcome == ConversationMutationOutcome.confirmed) {
      if (!isDelete ||
          feedbackContext == null ||
          !feedbackContext.mounted ||
          !current()) {
        return;
      }
      final l10n = AppLocalizations.of(feedbackContext)!;
      AppFeedback.success(
        feedbackContext,
        feedback == null
            ? l10n.conversationDeleted
            : l10n.agentChatDeleted(deletedAgent ?? item.engineLabel),
      );
      return;
    }
    final host =
        feedback?.context ??
        (feedbackContext?.mounted == true && current()
            ? feedbackContext
            : null);
    if (host != null && host.mounted) {
      AppFeedback.info(
        host,
        AppLocalizations.of(host)!.conversationListNotConfirmed,
      );
    }
  }

  void _reportDeleteRejection(int id) {
    reportActionFailure(
      event: LogEvents.chatConversationDeleteFailed,
      errorCode: AppErrorCode.hermesDeleteRemoteUnavailable,
      error: StateError('conversation_delete_rejected'),
      stackTrace: StackTrace.current,
      fields: {'conversationId': LogValue.ref(LogRef.rowId(id))},
    );
  }
}
