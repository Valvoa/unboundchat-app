// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../core/utils/markdown_plain_text.dart';
import '../../../../core/utils/markdown_normalizer.dart';
import '../../../chat/presentation/widgets/lightweight_markdown.dart';
import 'agent_workbench_surface.dart';

/// Collapsible, in-memory preview of the latest active model turn's reasoning.
class AgentThinkingStrip extends StatefulWidget {
  const AgentThinkingStrip({
    super.key,
    required this.turnIndex,
    required this.reasoningText,
  });

  final int turnIndex;
  final String reasoningText;

  @override
  State<AgentThinkingStrip> createState() => _AgentThinkingStripState();
}

class _AgentThinkingStripState extends State<AgentThinkingStrip> {
  var _expanded = false;

  @override
  void didUpdateWidget(AgentThinkingStrip oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.turnIndex != widget.turnIndex) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final reasoning = Utf16Sanitizer.prepareForTextLayout(
      widget.reasoningText,
    ).trim();
    if (reasoning.isEmpty) return const SizedBox.shrink();
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentThinkingStrip),
      button: true,
      expanded: _expanded,
      label: '${l10n.thinking}. ${l10n.agentThinkingToggle}',
      value: _expanded ? markdownToPlainText(reasoning) : null,
      onTap: () => setState(() => _expanded = !_expanded),
      excludeSemantics: true,
      child: Tooltip(
        message: l10n.agentThinkingToggle,
        child: AgentWorkbenchSurface(
          tone: AgentWorkbenchTone.live,
          margin: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
          borderRadius: AppRadius.rM,
          child: InkWell(
            onTap: () => setState(() => _expanded = !_expanded),
            borderRadius: AppRadius.rM,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: AppSpacing.s,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        AppIcons.autoAwesome,
                        size: 14,
                        color: context.chroma.accentInk,
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Text(
                        l10n.thinking,
                        style: AppTypography.compactLabel.copyWith(
                          fontWeight: FontWeight.w600,
                          color: context.chroma.textTertiary,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.s),
                      if (!_expanded)
                        Expanded(
                          child: Text(
                            markdownToPlainText(reasoning),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.supporting.copyWith(
                              color: context.chroma.textTertiary,
                            ),
                          ),
                        )
                      else
                        const Spacer(),
                      Icon(
                        _expanded ? AppIcons.expandLess : AppIcons.expandMore,
                        size: 14,
                        color: context.chroma.textDisabled,
                      ),
                    ],
                  ),
                  if (_expanded) ...[
                    const SizedBox(height: AppSpacing.s),
                    LightweightMarkdown(
                      content: replaceOutsideMarkdownCode(
                        reasoning,
                        RegExp(r'!\[[^\]]*\]\([^\)]*\)'),
                        (_) => '',
                      ),
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
