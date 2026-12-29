// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/database/database.dart';
import '../../../../../core/database/tables.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../data/repositories/agent_run_repository.dart';
import '../../../domain/agent_permission.dart';
import '../agent_workbench_surface.dart';

/// Longest free-text answer, matching the single-question row.
const _maxAnswerChars = 500;

/// One question of a Hermes `clarify` batch.
class AgentClarifyQuestion {
  /// Creates a question.
  const AgentClarifyQuestion({
    required this.question,
    this.id,
    this.choices = const [],
    this.multiSelect = false,
  });

  /// Parses the kernel's stored `questions` entries; invalid entries are
  /// dropped (the kernel already validated the batch it saved).
  static List<AgentClarifyQuestion> parseBatch(Object? raw) {
    if (raw is! List) return const [];
    final result = <AgentClarifyQuestion>[];
    for (final item in raw) {
      final map = item is String ? {'question': item} : item;
      if (map is! Map) continue;
      final text = map['question'];
      if (text is! String || text.trim().isEmpty) continue;
      final choices = [
        for (final choice in (map['choices'] as List?) ?? const [])
          if (choice is String && choice.trim().isNotEmpty) choice.trim(),
      ];
      result.add(
        AgentClarifyQuestion(
          question: text.trim(),
          id: map['id'] is String ? map['id'] as String : null,
          choices: choices,
          multiSelect: map['multi_select'] == true && choices.isNotEmpty,
        ),
      );
    }
    return result;
  }

  /// The question text.
  final String question;

  /// The model's own id, echoed back in the response.
  final String? id;

  /// Offered choices; the first is the model's recommendation.
  final List<String> choices;

  /// Whether several choices may be picked.
  final bool multiSelect;
}

/// The Hermes `clarify` form: up to five questions answered at once, each
/// single-select (recommended first, plus "Other"), multi-select, or open.
///
/// Answers are saved in the run's question metadata as Hermes `responses`
/// (`user_response` is a list for multi-select, empty when skipped), then the
/// kernel's pending question is released exactly like the one-question row.
class AgentClarifyForm extends ConsumerStatefulWidget {
  /// Creates the form.
  const AgentClarifyForm({
    super.key,
    required this.run,
    required this.scope,
    required this.questions,
  });

  /// The run parked on the question.
  final AgentRun run;

  /// The kernel's question scope (binds the answer to this exact request).
  final String scope;

  /// The questions, in order.
  final List<AgentClarifyQuestion> questions;

  @override
  ConsumerState<AgentClarifyForm> createState() => _AgentClarifyFormState();
}

class _AgentClarifyFormState extends ConsumerState<AgentClarifyForm> {
  late List<Set<String>> _selected;
  late List<TextEditingController> _other;
  bool _sending = false;

  @override
  void initState() {
    super.initState();
    _selected = [for (final _ in widget.questions) <String>{}];
    _other = [for (final _ in widget.questions) TextEditingController()];
  }

  @override
  void dispose() {
    for (final controller in _other) {
      controller.dispose();
    }
    super.dispose();
  }

  bool get _hasAnswer {
    for (var index = 0; index < widget.questions.length; index++) {
      if (_selected[index].isNotEmpty) return true;
      if (_other[index].text.trim().isNotEmpty) return true;
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return Semantics(
      container: true,
      liveRegion: true,
      child: AgentWorkbenchSurface(
        tone: AgentWorkbenchTone.attention,
        margin: const EdgeInsets.fromLTRB(0, AppSpacing.s, 0, 0),
        padding: const EdgeInsets.all(AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var index = 0; index < widget.questions.length; index++) ...[
              if (index > 0)
                Divider(height: AppSpacing.xl, color: chroma.borderSubtle),
              _QuestionBlock(
                question: widget.questions[index],
                selected: _selected[index],
                other: _other[index],
                enabled: !_sending,
                onToggle: (choice) => setState(() {
                  final selected = _selected[index];
                  if (widget.questions[index].multiSelect) {
                    if (!selected.remove(choice)) selected.add(choice);
                  } else {
                    final wasSelected = selected.contains(choice);
                    selected.clear();
                    if (!wasSelected) selected.add(choice);
                    _other[index].clear();
                  }
                }),
                onOtherChanged: () => setState(() {
                  if (!widget.questions[index].multiSelect &&
                      _other[index].text.trim().isNotEmpty) {
                    _selected[index].clear();
                  }
                }),
              ),
            ],
            const SizedBox(height: AppSpacing.m),
            Align(
              alignment: AlignmentDirectional.centerEnd,
              child: FilledButton(
                onPressed: _sending || !_hasAnswer ? null : _submit,
                style: FilledButton.styleFrom(
                  backgroundColor: chroma.accent,
                  foregroundColor: chroma.onAccent,
                  minimumSize: const Size(88, 44),
                ),
                child: Text(
                  widget.questions.length == 1
                      ? l10n.sendMessage
                      : l10n.runtimeActivityClarifySubmit,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  List<Map<String, Object?>> _responses() {
    final responses = <Map<String, Object?>>[];
    for (var index = 0; index < widget.questions.length; index++) {
      final question = widget.questions[index];
      final other = _other[index].text.trim();
      final picked = [
        for (final choice in question.choices)
          if (_selected[index].contains(choice)) choice,
      ];
      final Object answer = question.multiSelect
          ? [...picked, if (other.isNotEmpty) other]
          : picked.isNotEmpty
          ? picked.first
          : other;
      responses.add({
        if (question.id != null) 'id': question.id,
        'question': question.question,
        'choices_offered': question.choices.isEmpty ? null : question.choices,
        'user_response': answer,
      });
    }
    return responses;
  }

  Future<void> _submit() async {
    if (_sending || !_hasAnswer) return;
    final responses = _responses();
    await runGuardedAction<void>(
      context,
      event: LogEvents.agentRuntimeActivityQuestionSubmitFailed,
      setBusy: (busy) {
        if (mounted) setState(() => _sending = busy);
      },
      failureMessage: (l10n) => l10n.agentRunTimelineError,
      action: () async {
        final repository = ref.read(agentRunRepositoryProvider);
        final current = await repository.getRun(widget.run.id);
        if (current.status != AgentRunStatus.running) return;
        final metadata = repository.decodeMetadata(current.metadata);
        final pending = AgentPermissionState.fromRunMetadata(metadata)
            .pendingFor(
              AgentPermissionCategory.workspaceMetadataList,
              scope: widget.scope,
            );
        if (pending?.capabilityName != 'agent_ask_user' ||
            pending!.isExpired(DateTime.now())) {
          return;
        }
        await repository.updateMetadata(
          id: current.id,
          update: (metadata) {
            final raw = metadata['agentQuestion'];
            if (raw is! Map || raw['scope'] != widget.scope) return metadata;
            metadata['agentQuestion'] = {
              ...Map<String, dynamic>.from(raw),
              'responses': responses,
            };
            return metadata;
          },
        );
        await ref
            .read(agentRunPermissionActionsProvider)
            .allowOnceForRun(
              runId: current.id,
              category: AgentPermissionCategory.workspaceMetadataList,
              scope: widget.scope,
            );
      },
    );
  }
}

class _QuestionBlock extends StatelessWidget {
  const _QuestionBlock({
    required this.question,
    required this.selected,
    required this.other,
    required this.enabled,
    required this.onToggle,
    required this.onOtherChanged,
  });

  final AgentClarifyQuestion question;
  final Set<String> selected;
  final TextEditingController other;
  final bool enabled;
  final ValueChanged<String> onToggle;
  final VoidCallback onOtherChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final open = question.choices.isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(
            Utf16Sanitizer.prepareForTextLayout(question.question),
            style: AppTypography.controlLabel.copyWith(
              color: chroma.textPrimary,
            ),
          ),
        ),
        if (question.multiSelect)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Text(
              l10n.runtimeActivityClarifyMultiHint,
              style: AppTypography.supporting.copyWith(
                color: chroma.textTertiary,
              ),
            ),
          ),
        const SizedBox(height: AppSpacing.s),
        for (var index = 0; index < question.choices.length; index++)
          _ChoiceTile(
            label: question.choices[index],
            recommended: index == 0 && !question.multiSelect,
            multiSelect: question.multiSelect,
            selected: selected.contains(question.choices[index]),
            enabled: enabled,
            onTap: () => onToggle(question.choices[index]),
          ),
        Padding(
          padding: EdgeInsets.only(top: open ? 0 : AppSpacing.xs),
          child: TextField(
            controller: other,
            enabled: enabled,
            maxLength: _maxAnswerChars,
            minLines: 1,
            maxLines: 4,
            onChanged: (_) => onOtherChanged(),
            decoration: InputDecoration(
              labelText: open
                  ? l10n.agentQuestionAnswerHint
                  : l10n.runtimeActivityClarifyOther,
              hintText: open ? null : l10n.runtimeActivityClarifyOtherHint,
              counterText: '',
            ),
          ),
        ),
      ],
    );
  }
}

class _ChoiceTile extends StatelessWidget {
  const _ChoiceTile({
    required this.label,
    required this.recommended,
    required this.multiSelect,
    required this.selected,
    required this.enabled,
    required this.onTap,
  });

  final String label;
  final bool recommended;
  final bool multiSelect;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final icon = multiSelect
        ? (selected ? AppIcons.checkCircle : AppIcons.radioButtonUnchecked)
        : (selected
              ? AppIcons.radioButtonChecked
              : AppIcons.radioButtonUnchecked);
    return Semantics(
      button: true,
      checked: multiSelect ? selected : null,
      selected: multiSelect ? null : selected,
      inMutuallyExclusiveGroup: multiSelect ? null : true,
      enabled: enabled,
      onTap: enabled ? onTap : null,
      label: recommended
          ? '$label, ${l10n.runtimeActivityClarifyRecommended}'
          : label,
      excludeSemantics: true,
      child: InkWell(
        onTap: enabled ? onTap : null,
        borderRadius: AppRadius.rS,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              Icon(
                icon,
                size: 18,
                color: selected ? chroma.accent : chroma.textTertiary,
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: Utf16Sanitizer.prepareForTextLayout(label),
                      ),
                      if (recommended)
                        TextSpan(
                          text: '  ${l10n.runtimeActivityClarifyRecommended}',
                          style: AppTypography.supporting.copyWith(
                            color: chroma.accentInk,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                    ],
                  ),
                  style: AppTypography.controlValue.copyWith(
                    color: chroma.textPrimary,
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
