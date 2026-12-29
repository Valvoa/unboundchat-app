// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../projects/presentation/providers/project_providers.dart';
import 'conversation_icon.dart';

/// Generic in-page filter row (used by All chats / Favorites). Wraps an
/// [Interactive.folder] so the hover shift and active accent rail are
/// applied for free.
class FilterRow extends StatelessWidget {
  final Widget icon;
  final String label;
  final int count;
  final Widget? trailing;
  final String? semanticLabel;
  final bool active;
  final VoidCallback onTap;

  const FilterRow({
    super.key,
    required this.icon,
    required this.label,
    this.count = 0,
    this.trailing,
    this.semanticLabel,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.filter,
      active: active,
      semanticSelected: active,
      onTap: onTap,
      semanticLabel: semanticLabel ?? label,
      child: ExcludeSemantics(
        excluding: semanticLabel != null,
        child: Row(
          children: [
            IconTheme(
              data: IconThemeData(
                size: 18,
                color: active
                    ? context.chroma.accent
                    : context.chroma.textPrimary.withValues(alpha: 0.9),
              ),
              child: icon,
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            trailing ??
                Text(
                  count.toString(),
                  style: TextStyle(
                    fontFamily: AppTypography.metaMono.fontFamily,
                    fontSize: 11,
                    color: active
                        ? context.chroma.accent
                        : context.chroma.textDisabled,
                  ),
                ),
          ],
        ),
      ),
    );
  }
}

/// Folder count comes from the parent's visible list, sharing its archive and
/// empty-agent rules instead of starting an independent repository count.
class FolderFilterRow extends StatelessWidget {
  final Folder folder;
  final int count;
  final bool active;
  final VoidCallback onTap;

  const FolderFilterRow({
    super.key,
    required this.folder,
    required this.count,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.filter,
      active: active,
      semanticSelected: active,
      onTap: onTap,
      semanticLabel: folder.name,
      child: Row(
        children: [
          folderIconWidget(
            folder.icon,
            size: 18,
            color: active
                ? context.chroma.accent
                : context.chroma.textPrimary.withValues(alpha: 0.9),
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              folder.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Text(
            count.toString(),
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 11,
              color: active
                  ? context.chroma.accent
                  : context.chroma.textDisabled,
            ),
          ),
        ],
      ),
    );
  }
}

class ProjectFilterRow extends ConsumerWidget {
  final Project project;
  final bool active;
  final VoidCallback onTap;

  const ProjectFilterRow({
    super.key,
    required this.project,
    required this.active,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final countAsync = ref.watch(projectConversationCountProvider(project.id));
    return Interactive(
      style: InteractiveStyle.filter,
      active: active,
      semanticSelected: active,
      onTap: onTap,
      semanticLabel: project.name,
      child: Row(
        children: [
          folderIconWidget(
            project.icon,
            size: 18,
            color: active
                ? context.chroma.accent
                : context.chroma.textPrimary.withValues(alpha: 0.9),
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              project.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.3,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          countAsync.view(
            data: (count) => Text(
              count.toString(),
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11,
                color: active
                    ? context.chroma.accent
                    : context.chroma.textDisabled,
              ),
            ),
            loading: () => Text(
              '...',
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11,
                color: active
                    ? context.chroma.accent
                    : context.chroma.textDisabled,
              ),
            ),
            event: LogEvents.uiSectionUnavailable,
            fields: {'section': LogValue.token('conversations_project_count')},
            invisibleBecause: 'badge_sized_count_list_reports_its_own_failure',
          ),
        ],
      ),
    );
  }
}
