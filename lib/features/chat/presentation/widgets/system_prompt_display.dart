// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import 'conversation_icon.dart';
import '../widgets/system_prompt_selector.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Collapsible system prompt display at the top of the chat.
class SystemPromptDisplay extends ConsumerStatefulWidget {
  final int? conversationId;

  const SystemPromptDisplay({super.key, this.conversationId});

  @override
  ConsumerState<SystemPromptDisplay> createState() =>
      _SystemPromptDisplayState();
}

class _SystemPromptDisplayState extends ConsumerState<SystemPromptDisplay> {
  bool _isExpanded = false;

  @override
  Widget build(BuildContext context) {
    if (widget.conversationId == null) {
      return const SizedBox.shrink();
    }

    final promptAsync = ref.watch(
      conversationSystemPromptProvider(widget.conversationId!),
    );

    return promptAsync.view(
      data: (prompt) => prompt != null
          ? _buildPromptCard(context, prompt)
          : const SizedBox.shrink(),
      loading: () => const SizedBox.shrink(),
      event: LogEvents.uiSectionUnavailable,
      style: AsyncErrorStyle.inline,
      fields: {'section': LogValue.token('chat_system_prompt_display')},
    );
  }

  Widget _buildPromptCard(BuildContext context, SystemPrompt prompt) {
    return Container(
      margin: const EdgeInsets.fromLTRB(
        AppSpacing.s,
        4,
        AppSpacing.s,
        AppSpacing.s,
      ),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: Material(
        color: Colors.transparent,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            InkWell(
              onTap: () => setState(() => _isExpanded = !_isExpanded),
              borderRadius: BorderRadius.circular(AppRadius.s),
              hoverColor: context.chroma.surfaceRaised,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.m,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: context.chroma.accentContainer,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(color: context.chroma.accentBorder),
                      ),
                      child: systemPromptIconWidget(
                        prompt.icon,
                        builtInKey: prompt.builtInKey,
                        size: 14,
                        color: context.chroma.accent,
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            prompt.name,
                            style: TextStyle(
                              fontFamily: AppTypography.fontFamily,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          if (!_isExpanded)
                            Text(
                              prompt.content,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: AppTypography.fontFamily,
                                fontSize: 11.5,
                                color: context.chroma.textTertiary,
                              ),
                            ),
                        ],
                      ),
                    ),
                    Icon(
                      _isExpanded ? AppIcons.expandLess : AppIcons.expandMore,
                      size: 18,
                      color: context.chroma.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
            if (_isExpanded) ...[
              Divider(height: 1, color: context.chroma.borderSubtle),
              Padding(
                padding: const EdgeInsets.all(AppSpacing.m),
                child: SelectableText(
                  prompt.content,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: context.chroma.textSecondary,
                    height: 1.5,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
