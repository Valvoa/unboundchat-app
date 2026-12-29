// SPDX-License-Identifier: MIT
part of 'hermes_message_history.dart';

class _HermesReactionSnapshot extends StatelessWidget {
  const _HermesReactionSnapshot({required this.reactions});

  final List<HermesReaction> reactions;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Wrap(
        spacing: AppSpacing.xs,
        runSpacing: AppSpacing.xs,
        children: reactions
            .take(hermesMaximumReactionPairs)
            .map(
              (reaction) => Semantics(
                key: ValueKey(
                  'hermes-reaction-${reaction.actor.name}-${reaction.emoji}',
                ),
                container: true,
                label: l10n.agentReactionSemantics(
                  AgentIdentityScope.nameOf(context),
                  reaction.emoji,
                ),
                child: ExcludeSemantics(
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 32),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.s,
                      vertical: AppSpacing.xs,
                    ),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surfaceContainer,
                      borderRadius: AppRadius.rPill,
                      border: Border.all(
                        color: Theme.of(context).colorScheme.outlineVariant,
                      ),
                    ),
                    child: Text(reaction.emoji),
                  ),
                ),
              ),
            )
            .toList(growable: false),
      ),
    );
  }
}
