// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../data/providers/agent_runtime_provider.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/async_value_view.dart';
import '../../../domain/runtime/learning_receipt.dart';
import '../browser_live/agent_browser_live_dot.dart';
import 'runtime_activity_keys.dart';
import 'runtime_activity_labels.dart';
import 'runtime_line_diff.dart';

/// Before/after text of one learning change, shown in the review sheet.
class RuntimeLearningChange {
  /// Creates a change preview.
  const RuntimeLearningChange({this.title, this.before, this.after});

  /// What changed, e.g. `SKILL.md` or `MEMORY`.
  final String? title;

  /// Text before the change; null for something new.
  final String? before;

  /// Text after the change; null for a removal.
  final String? after;

  /// Whether there is anything to show.
  bool get isEmpty =>
      (before == null || before!.isEmpty) && (after == null || after!.isEmpty);
}

/// What the receipt UI needs from background learning.
///
/// The chat renders receipts from the [LearningReceipt] domain type only;
/// the coordinator behind this seam owns persistence, undo and approval.
abstract interface class RuntimeLearningReceiptSource {
  /// Receipts of one conversation, newest last.
  Stream<List<LearningReceipt>> watchReceipts(int conversationId);

  /// The before/after text of [action], or null when none is available.
  Future<RuntimeLearningChange?> loadChange(
    LearningReceipt receipt,
    LearningAction action,
  );

  /// Reverts [action] (skill rollback, memory undo, or discarding a proposal).
  Future<void> undo(LearningReceipt receipt, LearningAction action);

  /// Applies a staged memory proposal (D23).
  Future<void> approveProposal(LearningReceipt receipt, LearningAction action);
}

/// Stand-in until the learning coordinator is wired: no receipts, and every
/// action fails loudly instead of pretending to succeed.
class UnavailableRuntimeLearningReceiptSource
    implements RuntimeLearningReceiptSource {
  /// Creates the stand-in.
  const UnavailableRuntimeLearningReceiptSource();

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) =>
      Stream.value(const []);

  @override
  Future<RuntimeLearningChange?> loadChange(
    LearningReceipt receipt,
    LearningAction action,
  ) async => null;

  @override
  Future<void> undo(LearningReceipt receipt, LearningAction action) =>
      Future.error(UnsupportedError('learning_undo_unavailable'));

  @override
  Future<void> approveProposal(
    LearningReceipt receipt,
    LearningAction action,
  ) => Future.error(UnsupportedError('learning_approve_unavailable'));
}

/// Connects receipt watching, undo and approval to the learning coordinator.
final runtimeLearningReceiptSourceProvider =
    Provider<RuntimeLearningReceiptSource>(_CoordinatorReceiptSource.new);

class _CoordinatorReceiptSource implements RuntimeLearningReceiptSource {
  const _CoordinatorReceiptSource(this.ref);
  final Ref ref;

  @override
  Stream<List<LearningReceipt>> watchReceipts(int conversationId) async* {
    final coordinator = await ref.read(agentLearningCoordinatorProvider.future);
    yield* coordinator.watchReceipts(conversationId);
  }

  @override
  Future<RuntimeLearningChange?> loadChange(
    LearningReceipt receipt,
    LearningAction action,
  ) async {
    final name = action.skillName;
    final version = action.versionNumber;
    if (name == null || version == null) return null;
    final skills = await ref.read(agentRuntimeSkillStoreProvider.future);
    final before = version > 1
        ? await skills.versionSnapshot(name, version - 1)
        : null;
    final after = await skills.versionSnapshot(name, version);
    return RuntimeLearningChange(
      title: name,
      before: before?.toSkillMd(),
      after: after?.toSkillMd(),
    );
  }

  @override
  Future<void> undo(LearningReceipt receipt, LearningAction action) async =>
      (await ref.read(
        agentLearningCoordinatorProvider.future,
      )).undo(receipt, action);

  @override
  Future<void> approveProposal(
    LearningReceipt receipt,
    LearningAction action,
  ) async => (await ref.read(
    agentLearningCoordinatorProvider.future,
  )).approveProposal(receipt, action);
}

/// Receipts of one conversation.
final runtimeLearningReceiptsProvider = StreamProvider.autoDispose
    .family<List<LearningReceipt>, int>(
      (ref, conversationId) => ref
          .watch(runtimeLearningReceiptSourceProvider)
          .watchReceipts(conversationId),
    );

final _runtimeLearningChangeProvider = FutureProvider.autoDispose
    .family<RuntimeLearningChange?, (LearningReceipt, int)>((ref, key) async {
      final (receipt, index) = key;
      final action = receipt.actions[index];
      final loaded = await ref
          .watch(runtimeLearningReceiptSourceProvider)
          .loadChange(receipt, action);
      return loaded ?? runtimeLearningChangeFromAction(action);
    });

/// Actions undone or resolved in this app session, so their receipt row
/// stops offering the action before the coordinator's stream catches up.
final _resolvedLearningActionsProvider = StateProvider<Set<String>>(
  (ref) => const {},
);

// Match the coordinator's action identity, which survives deserialization and
// removal of earlier resolved actions. These session-only keys are never logged.
String _actionKey(LearningReceipt receipt, int index) =>
    jsonEncode([receipt.jobUuid, receipt.actions[index].toJson()]);

/// A preview derived from memory snapshots or staged proposal operations.
RuntimeLearningChange? runtimeLearningChangeFromAction(LearningAction action) {
  final proposal = action.proposalJson;
  if (proposal == null) {
    final token = action.memoryUndoJson;
    if (token == null) return null;
    // Undo tokens hold complete, ordered snapshots, not proposal operations.
    // Keep the entries verbatim so the preview reflects the actual undo target.
    final before = (token['before'] as List).cast<String>();
    final after = (token['after'] as List).cast<String>();
    final target = token['target'];
    final change = RuntimeLearningChange(
      title: target is String ? target.toUpperCase() : null,
      before: before.isEmpty ? null : before.join('\n'),
      after: after.isEmpty ? null : after.join('\n'),
    );
    return change.isEmpty ? null : change;
  }
  final source = proposal;
  final operations = source['operations'];
  final list = operations is List
      ? operations.whereType<Map>().toList()
      : [source];
  final before = <String>[];
  final after = <String>[];
  for (final operation in list) {
    final oldText = operation['old_text'] ?? operation['oldText'];
    final content = operation['content'] ?? operation['new_text'];
    if (oldText is String && oldText.trim().isNotEmpty) before.add(oldText);
    if (content is String && content.trim().isNotEmpty) after.add(content);
  }
  final target = source['target'];
  final change = RuntimeLearningChange(
    title: target is String ? target.toUpperCase() : null,
    before: before.isEmpty ? null : before.join('\n'),
    after: after.isEmpty ? null : after.join('\n'),
  );
  return change.isEmpty ? null : change;
}

/// One-line receipts for what background learning did after a turn.
class RuntimeLearningReceiptRows extends ConsumerWidget {
  /// Creates the receipt list.
  const RuntimeLearningReceiptRows({super.key, required this.receipts});

  /// Receipts of the turn, oldest first.
  final List<LearningReceipt> receipts;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final resolved = ref.watch(_resolvedLearningActionsProvider);
    final rows = <Widget>[];
    for (final receipt in receipts) {
      if (receipt.status == 'pending' || receipt.status == 'running') {
        rows.add(
          _LearningInProgressRow(label: l10n.runtimeActivityReceiptLearning),
        );
        continue;
      }
      if (receipt.status != 'completed') continue;
      for (var index = 0; index < receipt.actions.length; index++) {
        final action = receipt.actions[index];
        rows.add(
          _ReceiptRow(
            receipt: receipt,
            index: index,
            label: runtimeLearningActionLabel(l10n, action),
            icon: runtimeLearningActionIcon(action.kind),
            resolved: resolved.contains(_actionKey(receipt, index)),
          ),
        );
      }
    }
    if (rows.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: rows);
  }
}

class _LearningInProgressRow extends StatelessWidget {
  const _LearningInProgressRow({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      liveRegion: true,
      label: label,
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Row(
          children: [
            SizedBox(
              width: 20,
              child: Center(
                child: AgentBrowserLiveDot(
                  color: context.chroma.textTertiary,
                  active: true,
                  size: 5,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                label,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ReceiptRow extends StatelessWidget {
  const _ReceiptRow({
    required this.receipt,
    required this.index,
    required this.label,
    required this.icon,
    required this.resolved,
  });

  final LearningReceipt receipt;
  final int index;
  final String label;
  final IconData icon;
  final bool resolved;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final semanticLabel = l10n.runtimeActivityReceiptOpenSemantic(label);
    return Semantics(
      key: ValueKey(RuntimeActivityKeys.receipt(receipt.jobUuid, index)),
      button: true,
      label: semanticLabel,
      excludeSemantics: true,
      child: InkWell(
        borderRadius: AppRadius.rS,
        onTap: () => unawaited(
          showRuntimeLearningChangeSheet(
            context,
            receipt: receipt,
            actionIndex: index,
          ),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              SizedBox(
                width: 20,
                child: Icon(icon, size: 15, color: chroma.accentInk),
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.controlValue.copyWith(
                    color: resolved
                        ? chroma.textTertiary
                        : chroma.textSecondary,
                    decoration: resolved ? TextDecoration.lineThrough : null,
                  ),
                ),
              ),
              if (resolved)
                Text(
                  l10n.runtimeActivityUndone,
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              Icon(AppIcons.chevronRight, size: 16, color: chroma.textTertiary),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens the review sheet for one learning action: the diff and Undo, or
/// Approve/Discard for a staged memory proposal.
Future<void> showRuntimeLearningChangeSheet(
  BuildContext context, {
  required LearningReceipt receipt,
  required int actionIndex,
}) {
  return showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (_) => SafeArea(
      top: false,
      child: RuntimeLearningChangeSheet(
        receipt: receipt,
        actionIndex: actionIndex,
      ),
    ),
  );
}

/// The diff of one learning action with its Undo / Approve / Discard actions.
class RuntimeLearningChangeSheet extends ConsumerStatefulWidget {
  /// Creates the sheet.
  const RuntimeLearningChangeSheet({
    super.key,
    required this.receipt,
    required this.actionIndex,
  });

  /// The receipt the action belongs to.
  final LearningReceipt receipt;

  /// Index into [LearningReceipt.actions].
  final int actionIndex;

  @override
  ConsumerState<RuntimeLearningChangeSheet> createState() =>
      _RuntimeLearningChangeSheetState();
}

class _RuntimeLearningChangeSheetState
    extends ConsumerState<RuntimeLearningChangeSheet> {
  bool _busy = false;

  LearningAction get _action => widget.receipt.actions[widget.actionIndex];

  bool get _isProposal =>
      _action.kind == LearningActionKind.memoryProposalStaged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final resolved = ref
        .watch(_resolvedLearningActionsProvider)
        .contains(_actionKey(widget.receipt, widget.actionIndex));
    final change = ref.watch(
      _runtimeLearningChangeProvider((widget.receipt, widget.actionIndex)),
    );
    return Semantics(
      key: const ValueKey(RuntimeActivityKeys.receiptSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.85,
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.m,
            AppSpacing.l,
            AppSpacing.l,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                child: Text(
                  l10n.runtimeActivityReceiptSheetTitle,
                  style: AppTypography.sectionTitle.copyWith(
                    color: chroma.textPrimary,
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Row(
                children: [
                  Icon(
                    runtimeLearningActionIcon(_action.kind),
                    size: 15,
                    color: chroma.accentInk,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      runtimeLearningActionLabel(l10n, _action),
                      style: AppTypography.controlValue.copyWith(
                        color: chroma.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
              if (_isProposal) ...[
                const SizedBox(height: AppSpacing.s),
                Text(
                  l10n.runtimeActivityReceiptProposalHint,
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.m),
              Flexible(
                child: change.view(
                  data: (value) => value == null || value.isEmpty
                      ? Text(
                          l10n.runtimeActivityReceiptNoPreview,
                          style: AppTypography.supporting.copyWith(
                            color: chroma.textTertiary,
                          ),
                        )
                      : RuntimeDiffView(change: value),
                  loading: () => const Padding(
                    padding: EdgeInsets.all(AppSpacing.l),
                    child: Center(child: CircularProgressIndicator()),
                  ),
                  event: LogEvents.uiSectionUnavailable,
                  fields: {'section': LogValue.token('runtime_learning_diff')},
                ),
              ),
              const SizedBox(height: AppSpacing.m),
              if (resolved)
                Text(
                  _isProposal
                      ? l10n.runtimeActivityApproved
                      : l10n.runtimeActivityUndone,
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                )
              else
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.s,
                  children: _isProposal
                      ? [
                          _SheetButton(
                            keyValue: RuntimeActivityKeys.receiptDiscard,
                            label: l10n.runtimeActivityDiscard,
                            onPressed: _busy
                                ? null
                                : () => _run(approve: false),
                          ),
                          _SheetButton(
                            keyValue: RuntimeActivityKeys.receiptApprove,
                            label: l10n.runtimeActivityApprove,
                            filled: true,
                            onPressed: _busy ? null : () => _run(approve: true),
                          ),
                        ]
                      : [
                          _SheetButton(
                            keyValue: RuntimeActivityKeys.receiptUndo,
                            label: l10n.runtimeActivityUndo,
                            icon: AppIcons.restore,
                            onPressed: _busy
                                ? null
                                : () => _run(approve: false),
                          ),
                        ],
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _run({required bool approve}) async {
    final source = ref.read(runtimeLearningReceiptSourceProvider);
    final done = await runGuardedAction<bool>(
      context,
      event: approve
          ? LogEvents.agentRuntimeActivityReceiptApproveFailed
          : LogEvents.agentRuntimeActivityReceiptUndoFailed,
      setBusy: (busy) => setState(() => _busy = busy),
      failureMessage: (l10n) => l10n.runtimeActivityReceiptActionFailed,
      fields: {'action': LogValue.token(_action.kind.name)},
      action: () async {
        if (approve) {
          await source.approveProposal(widget.receipt, _action);
        } else {
          await source.undo(widget.receipt, _action);
        }
        return true;
      },
    );
    if (done != true || !mounted) return;
    final key = _actionKey(widget.receipt, widget.actionIndex);
    ref
        .read(_resolvedLearningActionsProvider.notifier)
        .update((current) => {...current, key});
    final l10n = AppLocalizations.of(context)!;
    AppFeedback.success(
      context,
      approve ? l10n.runtimeActivityApproved : l10n.runtimeActivityUndone,
    );
  }
}

class _SheetButton extends StatelessWidget {
  const _SheetButton({
    required this.keyValue,
    required this.label,
    required this.onPressed,
    this.icon,
    this.filled = false,
  });

  final String keyValue;
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final child = icon == null
        ? Text(label)
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15),
              const SizedBox(width: AppSpacing.xs),
              Text(label),
            ],
          );
    return Semantics(
      button: true,
      enabled: onPressed != null,
      label: label,
      excludeSemantics: true,
      child: filled
          ? FilledButton(
              key: ValueKey(keyValue),
              onPressed: onPressed,
              style: FilledButton.styleFrom(
                backgroundColor: chroma.accent,
                foregroundColor: chroma.onAccent,
                minimumSize: const Size(88, 44),
              ),
              child: child,
            )
          : OutlinedButton(
              key: ValueKey(keyValue),
              onPressed: onPressed,
              style: OutlinedButton.styleFrom(
                foregroundColor: chroma.textPrimary,
                side: BorderSide(color: chroma.borderStrong),
                minimumSize: const Size(88, 44),
              ),
              child: child,
            ),
    );
  }
}

/// A compact unified diff of a learning change.
class RuntimeDiffView extends StatelessWidget {
  /// Creates the diff view.
  const RuntimeDiffView({super.key, required this.change});

  /// The change to render.
  final RuntimeLearningChange change;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final hunks = runtimeDiffHunks(
      runtimeLineDiff(change.before, change.after),
    );
    final style = AppTypography.mono.copyWith(
      fontSize: 12,
      height: 1.4,
      letterSpacing: 0,
      color: chroma.textSecondary,
    );
    return Container(
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: ClipRRect(
        borderRadius: AppRadius.rS,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (change.title != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                    AppSpacing.m,
                    AppSpacing.xs,
                    AppSpacing.m,
                    AppSpacing.xs,
                  ),
                  child: Text(
                    change.title!,
                    style: AppTypography.badge.copyWith(
                      color: chroma.textTertiary,
                    ),
                  ),
                ),
              for (final line in hunks)
                if (line == null)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.m,
                      vertical: 2,
                    ),
                    child: Text(
                      '⋯',
                      style: style.copyWith(color: chroma.textTertiary),
                    ),
                  )
                else
                  Container(
                    color: switch (line.op) {
                      RuntimeDiffOp.added => chroma.successContainer,
                      RuntimeDiffOp.removed => chroma.dangerContainer,
                      RuntimeDiffOp.same => null,
                    },
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.m,
                      vertical: 1,
                    ),
                    child: Semantics(
                      label: switch (line.op) {
                        RuntimeDiffOp.added => '+ ${line.text}',
                        RuntimeDiffOp.removed => '− ${line.text}',
                        RuntimeDiffOp.same => line.text,
                      },
                      excludeSemantics: true,
                      child: Text(
                        '${switch (line.op) {
                          RuntimeDiffOp.added => '+',
                          RuntimeDiffOp.removed => '−',
                          RuntimeDiffOp.same => ' ',
                        }} ${line.text}',
                        style: line.op == RuntimeDiffOp.removed
                            ? style.copyWith(
                                decoration: TextDecoration.lineThrough,
                              )
                            : style,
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
