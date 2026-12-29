// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../data/providers/runtime_hub_providers.dart';
import '../../data/repositories/agent_memory_store_repository.dart';
import '../../domain/memory_store/memory_store.dart';
import 'runtime_hub_keys.dart';
import 'runtime_hub_widgets.dart';

/// Longest single entry the store accepts (contract D14).
const runtimeHubMaxEntryChars = 2000;

/// Why an edited entry cannot be saved, or null when it can.
enum RuntimeHubEntryProblem {
  /// Nothing typed.
  empty,

  /// Unchanged, or the same text is already saved.
  duplicate,

  /// One entry longer than [runtimeHubMaxEntryChars].
  entryTooLong,

  /// The store would go over its limit.
  overBudget,
}

/// Characters the store uses once [text] replaces [original] (or is added).
int runtimeHubCharsAfter(
  List<String> entries,
  String text, {
  String? original,
}) {
  final next = [
    for (final entry in entries)
      if (entry != original) entry,
    if (text.trim().isNotEmpty) text.trim(),
  ];
  return runtimeHubStoreChars(next, delimiter: entryDelimiter);
}

/// Checks [text] against the store rules before anything is written.
RuntimeHubEntryProblem? runtimeHubEntryProblem(
  List<String> entries,
  String text, {
  required int limit,
  String? original,
}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) return RuntimeHubEntryProblem.empty;
  if (trimmed == original || (original == null && entries.contains(trimmed))) {
    return RuntimeHubEntryProblem.duplicate;
  }
  if (trimmed.runes.length > runtimeHubMaxEntryChars) {
    return RuntimeHubEntryProblem.entryTooLong;
  }
  if (runtimeHubCharsAfter(entries, trimmed, original: original) > limit) {
    return RuntimeHubEntryProblem.overBudget;
  }
  return null;
}

/// Opens the entry editor for [target]; saves a new entry, or replaces
/// [original]. [initialText] pre-fills a new entry (an archived fact).
Future<void> runtimeHubEditEntry(
  BuildContext context,
  WidgetRef ref, {
  required HermesMemoryTarget target,
  required List<String> entries,
  String? original,
  String? initialText,
}) async {
  // Read before awaiting: the calling row may be gone once the dialog closes.
  final repo = ref.read(runtimeHubMemoryRepositoryProvider);
  final text = await showAppDialog<String>(
    context: context,
    builder: (_) => _EntryEditor(
      target: target,
      entries: entries,
      original: original,
      initialText: initialText ?? original ?? '',
    ),
  );
  if (text == null || !context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  final replacing = original != null;
  final outcome = await runGuardedAction<MemoryWriteOutcome>(
    context,
    event: LogEvents.agentRuntimeHubMemoryWriteFailed,
    fields: {
      'action': LogValue.token(replacing ? 'replace' : 'add'),
      'target': LogValue.token(target.name),
    },
    failureMessage: (l10n) => l10n.runtimeHubMemorySaveFailed,
    action: () async {
      final result = await repo.apply(
        MemoryToolRequest(target, [
          if (replacing)
            ReplaceMemoryOperation(original, text)
          else
            AddMemoryOperation(text),
        ], isBatch: false),
        applier: MemoryBatchApplier(),
        actor: MemoryWriteActor.user,
      );
      if (result.response['success'] != true) {
        throw StateError('memory_write_refused');
      }
      return result;
    },
  );
  final undo = outcome?.undo;
  if (outcome == null || !context.mounted) return;
  AppFeedback.show(
    context,
    message: l10n.runtimeHubEntrySaved,
    level: FeedbackLevel.success,
    actionLabel: undo == null ? null : l10n.runtimeActivityUndo,
    onAction: undo == null
        ? null
        : () => runtimeHubUndo('memory_write', () async {
            final result = await repo.undo(undo, actor: MemoryWriteActor.user);
            if (result.response['success'] != true) {
              throw StateError('memory_undo_conflict');
            }
          }),
  );
}

/// Explains that a fact does not fit [target]. Resolves to true when the user
/// wants to shorten it in the editor.
Future<bool> showRuntimeHubStoreFullDialog(
  BuildContext context, {
  required HermesMemoryTarget target,
  required int needed,
  required int used,
  required int limit,
  bool entryTooLong = false,
}) async {
  final l10n = AppLocalizations.of(context)!;
  String n(int value) => runtimeHubNumber(context, value);
  final left = (limit - used).clamp(0, limit);
  final result = await showAppDialog<bool>(
    context: context,
    builder: (dialogContext) => AppDialog(
      icon: AppIcons.warningAmberOutlined,
      iconColor: dialogContext.chroma.warning,
      title: entryTooLong
          ? l10n.runtimeHubEntryTooLongTitle
          : target == HermesMemoryTarget.memory
          ? l10n.runtimeHubMemoryFullTitle
          : l10n.runtimeHubProfileFullTitle,
      body: Text(
        entryTooLong
            ? l10n.runtimeHubEntryTooLong(n(runtimeHubMaxEntryChars))
            : l10n.runtimeHubStoreFullBody(
                n(needed),
                n(left),
                n(used),
                n(limit),
              ),
        style: AppTypography.note.copyWith(
          fontSize: 14,
          color: dialogContext.chroma.textSecondary,
        ),
      ),
      actions: [
        AppDialogButton(
          label: l10n.close,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.of(dialogContext).pop(false),
        ),
        AppDialogButton(
          label: l10n.runtimeHubArchiveEditAdd,
          icon: AppIcons.editOutlined,
          onPressed: () => Navigator.of(dialogContext).pop(true),
        ),
      ],
    ),
  );
  return result == true;
}

class _EntryEditor extends StatefulWidget {
  const _EntryEditor({
    required this.target,
    required this.entries,
    required this.original,
    required this.initialText,
  });

  final HermesMemoryTarget target;
  final List<String> entries;
  final String? original;
  final String initialText;

  @override
  State<_EntryEditor> createState() => _EntryEditorState();
}

class _EntryEditorState extends State<_EntryEditor> {
  late final _controller = TextEditingController(text: widget.initialText);

  @override
  void initState() {
    super.initState();
    _controller.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  int get _limit => widget.target == HermesMemoryTarget.memory
      ? memoryCharLimit
      : userCharLimit;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final memory = widget.target == HermesMemoryTarget.memory;
    final text = _controller.text;
    final problem = runtimeHubEntryProblem(
      widget.entries,
      text,
      limit: _limit,
      original: widget.original,
    );
    final after = runtimeHubCharsAfter(
      widget.entries,
      text,
      original: widget.original,
    );
    String n(int value) => runtimeHubNumber(context, value);
    final error = switch (problem) {
      RuntimeHubEntryProblem.entryTooLong => l10n.runtimeHubEntryTooLong(
        n(runtimeHubMaxEntryChars),
      ),
      RuntimeHubEntryProblem.overBudget => l10n.runtimeHubEntryOverBudget(
        n(after - _limit),
      ),
      RuntimeHubEntryProblem.duplicate when widget.original == null =>
        l10n.runtimeHubEntryDuplicate,
      _ => null,
    };
    final title = widget.original != null
        ? l10n.runtimeHubEntryEditTitle
        : memory
        ? l10n.runtimeHubEntryAddMemoryTitle
        : l10n.runtimeHubEntryAddProfileTitle;
    return AppDialog(
      title: title,
      maxWidth: 520,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            memory
                ? l10n.runtimeHubEntryMemoryHint
                : l10n.runtimeHubEntryProfileHint,
            style: AppTypography.note.copyWith(
              fontSize: 13,
              color: c.textTertiary,
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          TextField(
            key: const ValueKey(RuntimeHubKeys.entryField),
            controller: _controller,
            autofocus: true,
            minLines: 3,
            maxLines: 8,
            keyboardType: TextInputType.multiline,
            textCapitalization: TextCapitalization.sentences,
            style: AppTypography.note.copyWith(
              fontSize: 14,
              color: c.textPrimary,
            ),
            decoration: appDialogInputDecoration(
              context,
              hint: memory
                  ? l10n.runtimeHubEntryMemoryPlaceholder
                  : l10n.runtimeHubEntryProfilePlaceholder,
            ).copyWith(errorText: error, errorMaxLines: 3),
          ),
          const SizedBox(height: AppSpacing.s),
          RuntimeHubBudgetBar(
            used: after,
            limit: _limit,
            caption: l10n.runtimeHubBudget(n(after), n(_limit)),
            semanticLabel: l10n.runtimeHubBudgetSemantic(
              memory
                  ? l10n.runtimeSettingsMemoryTitle
                  : l10n.agentMemoryProfileTitle,
            ),
          ),
        ],
      ),
      actions: [
        AppDialogButton(
          label: l10n.cancel,
          variant: AppDialogButtonVariant.ghost,
          onPressed: () => Navigator.of(context).pop(),
        ),
        AppDialogButton(
          key: const ValueKey(RuntimeHubKeys.entrySave),
          label: l10n.save,
          onPressed: problem == null
              ? () => Navigator.of(context).pop(text.trim())
              : null,
        ),
      ],
    );
  }
}
