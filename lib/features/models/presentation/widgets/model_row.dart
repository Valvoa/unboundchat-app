// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'dart:math' as math;
import 'package:phosphor_flutter/phosphor_flutter.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../data/repositories/model_repository.dart';
import '../../domain/cost_tier.dart';

/// One selectable model, with its real price tier and separate row actions.
class ModelRow extends StatelessWidget {
  const ModelRow({
    required this.model,
    required this.isSelected,
    required this.isFavorite,
    required this.hasCustomSettings,
    required this.onTap,
    this.onToggleFavorite,
    this.onOpenSettings,
    this.showTags = true,
    this.showActions = true,
    super.key,
  }) : assert(
         !showActions || (onToggleFavorite != null && onOpenSettings != null),
       );

  final UnifiedModel model;
  final bool isSelected;
  final bool isFavorite;
  final bool hasCustomSettings;
  final ValueChanged<Rect> onTap;
  final VoidCallback? onToggleFavorite;
  final VoidCallback? onOpenSettings;
  final bool showTags;
  final bool showActions;

  static Color tierColor(BuildContext context, CostTier tier) {
    final c = context.chroma;
    return switch (tier) {
      CostTier.free => c.costFree,
      CostTier.budget => c.costBudget,
      CostTier.low => c.costLow,
      CostTier.mid => c.costMid,
      CostTier.high => c.costHigh,
      CostTier.premium => c.costPremium,
      CostTier.unknown => c.costUnknown,
    };
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final name = model.name.isEmpty ? model.id : model.name;
    final tier = costTierFor(model);
    final tags = <Widget>[
      if (model.supportsVision)
        CapabilityTag(
          label: l10n.modelTagVision,
          variant: CapabilityTagVariant.vision,
        ),
      if (model.supportsReasoning)
        CapabilityTag(
          label: l10n.modelTagReasoning,
          variant: CapabilityTagVariant.reasoning,
        ),
      if (model.supportsTools)
        CapabilityTag(
          label: l10n.modelCapabilityTools,
          variant: CapabilityTagVariant.neutral,
        ),
      if (model.supportsZdr)
        CapabilityTag(
          label: l10n.modelTagZdr,
          variant: CapabilityTagVariant.zdr,
        ),
      if (model.id.toLowerCase().contains(':free'))
        CapabilityTag(
          label: l10n.modelTagFree,
          variant: CapabilityTagVariant.free,
        ),
    ];
    return Interactive(
      style: InteractiveStyle.modelRow,
      active: isSelected,
      semanticSelected: isSelected,
      onTap: () {
        final box = context.findRenderObject();
        if (box is RenderBox && box.hasSize) {
          onTap(box.localToGlobal(Offset.zero) & box.size);
        }
      },
      semanticLabel: name,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: tierColor(context, tier),
              borderRadius: BorderRadius.circular(AppRadius.tile),
            ),
            child: Text(
              switch (model.provider) {
                ApiProviderType.openRouter => 'OR',
                ApiProviderType.openAi => 'OA',
                ApiProviderType.chatGpt => 'CG',
                ApiProviderType.google => 'G',
                ApiProviderType.selfHosted => 'SH',
              },
              style: AppTypography.tagMono.copyWith(
                fontWeight: FontWeight.w700,
                color: context.chroma.canvas,
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.rowTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  [
                    model.provider.displayName,
                    if (model.contextLength != null)
                      '${(model.contextLength! / 1000).round()}K ctx',
                    if (tier == CostTier.unknown) l10n.modelCostTierPending,
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
                if (showTags && tags.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Wrap(spacing: 4, runSpacing: 4, children: tags),
                ],
              ],
            ),
          ),
          const SizedBox(width: 4),
          if (!showActions && isSelected)
            Icon(AppIcons.check, color: context.chroma.accentInk),
          if (showActions)
            SizedBox.square(
              dimension: 44,
              child: Interactive(
                style: InteractiveStyle.iconGhost,
                semanticLabel: l10n.modelSettings,
                onTap: onOpenSettings!,
                child: Icon(
                  AppIcons.tune,
                  size: 20,
                  color: hasCustomSettings
                      ? context.chroma.accentInk
                      : context.chroma.textSecondary,
                ),
              ),
            ),
          if (showActions)
            ModelFavoriteStar(
              isFavorite: isFavorite,
              label: l10n.modelFavoriteToggle,
              onToggle: onToggleFavorite!,
            ),
        ],
      ),
    );
  }
}

/// The animated favorite star shared by model and agent rows.
class ModelFavoriteStar extends StatefulWidget {
  const ModelFavoriteStar({
    super.key,
    required this.isFavorite,
    required this.label,
    required this.onToggle,
  });
  final bool isFavorite;
  final String label;
  final VoidCallback onToggle;
  @override
  State<ModelFavoriteStar> createState() => _ModelFavoriteStarState();
}

class _ModelFavoriteStarState extends State<ModelFavoriteStar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pop = AnimationController(
    vsync: this,
    duration: AppMotionFx.starPop,
  );

  @override
  void dispose() {
    _pop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 44,
    child: Builder(
      builder: (buttonContext) => Interactive(
        style: InteractiveStyle.iconGhost,
        semanticLabel: widget.label,
        semanticSelected: widget.isFavorite,
        onTap: () {
          if (!widget.isFavorite) {
            PixelFx.burstAt(
              context,
              target: buttonContext,
              spec: PixelBurst.star,
            );
            if (!AppMotion.reduce(context)) {
              _pop.forward(from: 0);
            }
          }
          widget.onToggle();
        },
        child: AnimatedBuilder(
          animation: _pop,
          builder: (context, _) {
            final t = _pop.value;
            final peak = t < .4
                ? AppMotion.easeSpring.transform(t / .4)
                : 1 - AppMotion.easeSpring.transform((t - .4) / .6);
            final amount = AppMotion.reduce(context)
                ? 0.0
                : peak.clamp(0.0, 1.0);
            return Transform.rotate(
              angle: 18 * math.pi / 180 * amount,
              child: Transform.scale(
                scale: 1 + .4 * amount,
                child: Icon(
                  widget.isFavorite
                      ? PhosphorIconsFill.star
                      : PhosphorIconsRegular.star,
                  size: 20,
                  color: widget.isFavorite
                      ? context.chroma.warning
                      : context.chroma.textDisabled,
                ),
              ),
            );
          },
        ),
      ),
    ),
  );
}
