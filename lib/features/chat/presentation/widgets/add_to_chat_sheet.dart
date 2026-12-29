// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../../../../services/file/attachment_capabilities.dart';
import '../../../models/data/repositories/model_repository.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Attachment sheet with optional Deep research and Private chat actions.
class AddToChatSheet extends ConsumerWidget {
  final VoidCallback onPickImage;
  final VoidCallback onTakePhoto;
  final VoidCallback onPickDocument;
  final UnifiedModel? model;

  /// Rows shown under the attachment tiles.
  final List<Widget> extraActions;

  const AddToChatSheet({
    super.key,
    required this.onPickImage,
    required this.onTakePhoto,
    required this.onPickDocument,
    this.model,
    this.extraActions = const [],
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final supportsDocuments = AttachmentCapabilities.supportsAnyDocuments(
      model,
    );

    return SafeArea(
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          AppSpacing.l,
          AppSpacing.s,
          AppSpacing.l,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(
                      start: AppSpacing.xs,
                    ),
                    child: Text(
                      l10n.addToChat,
                      style: TextStyle(
                        color: context.chroma.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                Interactive(
                  style: InteractiveStyle.icon,
                  onTap: () => Navigator.pop(context),
                  semanticLabel: l10n.close,
                  child: const Icon(AppIcons.close, size: 18),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final actions = <Widget>[
                    if (PlatformUI.isMobile)
                      _AttachmentTile(
                        icon: AppIcons.cameraAlt,
                        label: l10n.camera,
                        onTap: () {
                          Navigator.pop(context);
                          onTakePhoto();
                        },
                      ),
                    _AttachmentTile(
                      icon: AppIcons.photoLibrary,
                      label: l10n.photos,
                      onTap: () {
                        Navigator.pop(context);
                        onPickImage();
                      },
                    ),
                    if (supportsDocuments)
                      _AttachmentTile(
                        icon: AppIcons.insertDriveFile,
                        label: l10n.files,
                        onTap: () {
                          Navigator.pop(context);
                          onPickDocument();
                        },
                      ),
                  ];
                  const gap = AppSpacing.m;
                  final columns = ((constraints.maxWidth + gap) / (92 + gap))
                      .floor()
                      .clamp(1, actions.length);
                  final width =
                      (constraints.maxWidth - gap * (columns - 1)) / columns;
                  return Wrap(
                    spacing: gap,
                    runSpacing: gap,
                    children: [
                      for (var index = 0; index < actions.length; index++)
                        SizedBox(
                          width: width,
                          child: StaggeredReveal(
                            index: index,
                            step: AppMotion.stagger * 1.25,
                            child: actions[index],
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
            if (extraActions.isNotEmpty) ...[
              const SizedBox(height: AppSpacing.m),
              Padding(
                padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: extraActions,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Attachment tile (Camera / Photos / Files). Matches the
/// `_Pill` pattern from EmptyStatePillRow but in a card shape:
/// surface + subtle border resting, raised surface + accent border on hover,
/// foreground on hover.
class _AttachmentTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  const _AttachmentTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: InteractiveStyle.action,
      onTap: onTap,
      semanticLabel: label,
      padding: EdgeInsets.zero,
      builder: (context, state, _) {
        final labelColor = state.hovered
            ? context.chroma.accent
            : context.chroma.textSecondary;
        return AnimatedContainer(
          duration: AppMotion.accessible(context, AppMotion.fast),
          curve: AppMotion.easeOut,
          constraints: const BoxConstraints(minHeight: 92),
          decoration: BoxDecoration(
            color: state.hovered
                ? context.chroma.surfaceRaised
                : context.chroma.surface,
            borderRadius: AppRadius.rM,
            border: Border.all(
              color: state.hovered
                  ? context.chroma.accentBorder
                  : context.chroma.borderSubtle,
            ),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: context.chroma.surfaceRaised,
                  borderRadius: BorderRadius.circular(AppRadius.tile),
                ),
                child: SizedBox.square(
                  dimension: 36,
                  child: Icon(icon, size: 20, color: context.chroma.accentInk),
                ),
              ),
              const SizedBox(height: AppSpacing.s),
              Text(
                label,
                style: AppTypography.rowTitle.copyWith(color: labelColor),
              ),
            ],
          ),
        );
      },
    );
  }
}
