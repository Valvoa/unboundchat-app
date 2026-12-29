// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/spacing.dart';
import '../../../../../core/database/database.dart';
import '../../../../../core/database/tables.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../data/repositories/agent_run_repository.dart';
import '../../../domain/agent_permission.dart';
import 'agent_clarify_form.dart';

/// A saved question stays visible while a run waits for the user's choice.
class AgentQuestionRow extends ConsumerStatefulWidget {
  const AgentQuestionRow({super.key, required this.run});

  final AgentRun run;

  @override
  ConsumerState<AgentQuestionRow> createState() => _AgentQuestionRowState();
}

class _AgentQuestionRowState extends ConsumerState<AgentQuestionRow> {
  final _answer = TextEditingController();
  bool _sending = false;

  @override
  void dispose() {
    _answer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final raw = ref
        .read(agentRunRepositoryProvider)
        .decodeMetadata(widget.run.metadata);
    if (raw['agentQuestion'] is! Map) {
      return const SizedBox.shrink();
    }
    final question = (raw['agentQuestion'] as Map).cast<String, dynamic>();
    final text = question['question'];
    final scope = question['scope'];
    if (text is! String || scope is! String) {
      return const SizedBox.shrink();
    }
    final pending = AgentPermissionState.fromRunMetadata(
      raw.cast<String, dynamic>(),
    ).pendingFor(AgentPermissionCategory.workspaceMetadataList, scope: scope);
    if (pending?.capabilityName != 'agent_ask_user' ||
        pending!.isExpired(DateTime.now())) {
      return const SizedBox.shrink();
    }
    // Runtime v2 `clarify` saves the whole Hermes batch; it gets the form
    // with multi-question, multi-select and "Other" answers.
    final batch = AgentClarifyQuestion.parseBatch(question['questions']);
    if (batch.isNotEmpty) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
        child: AgentClarifyForm(
          key: ValueKey(scope),
          run: widget.run,
          scope: scope,
          questions: batch,
        ),
      );
    }
    final options =
        (question['options'] as List?)?.whereType<String>().toList() ??
        const <String>[];
    final allowFreeText = question['allow_free_text'] != false;
    return Semantics(
      container: true,
      liveRegion: true,
      label: text,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
        child: Card(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.m),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(text, style: Theme.of(context).textTheme.titleMedium),
                if (options.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.s),
                  Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.s,
                    children: [
                      for (final option in options)
                        Semantics(
                          button: true,
                          label: option,
                          child: OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              minimumSize: const Size(44, 44),
                            ),
                            onPressed: _sending
                                ? null
                                : () => _submit(scope, option, option),
                            child: Text(option),
                          ),
                        ),
                    ],
                  ),
                ],
                if (allowFreeText) ...[
                  const SizedBox(height: AppSpacing.s),
                  TextField(
                    controller: _answer,
                    maxLength: 500,
                    decoration: InputDecoration(
                      labelText: l10n.agentQuestionAnswerHint,
                    ),
                    onSubmitted: (value) => _submit(scope, value, null),
                  ),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(44, 44),
                    ),
                    onPressed: _sending
                        ? null
                        : () => _submit(scope, _answer.text, null),
                    child: Text(l10n.sendMessage),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _submit(String scope, String answer, String? option) async {
    final clean = answer.trim();
    if (_sending || clean.isEmpty || clean.length > 500) return;
    setState(() => _sending = true);
    try {
      final repository = ref.read(agentRunRepositoryProvider);
      final current = await repository.getRun(widget.run.id);
      if (current.status != AgentRunStatus.running) return;
      final metadata = repository.decodeMetadata(current.metadata);
      final pending = AgentPermissionState.fromRunMetadata(
        metadata,
      ).pendingFor(AgentPermissionCategory.workspaceMetadataList, scope: scope);
      if (pending?.capabilityName != 'agent_ask_user' ||
          pending!.isExpired(DateTime.now())) {
        return;
      }
      await repository.updateMetadata(
        id: current.id,
        update: (metadata) {
          final raw = metadata['agentQuestion'];
          if (raw is! Map || raw['scope'] != scope) return metadata;
          metadata['agentQuestion'] = {
            ...Map<String, dynamic>.from(raw),
            'answer': clean,
            'chosen_option': ?option,
          };
          return metadata;
        },
      );
      await ref
          .read(agentRunPermissionActionsProvider)
          .allowOnceForRun(
            runId: current.id,
            category: AgentPermissionCategory.workspaceMetadataList,
            scope: scope,
          );
    } catch (error) {
      if (mounted) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.agentRunTimelineError,
        );
      }
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }
}
