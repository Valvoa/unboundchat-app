// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../features/models/data/repositories/model_repository.dart';
import '../../features/models/domain/cost_tier.dart';
import '../../core/config/typography.dart';
import '../../core/config/spacing.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Colour treatment for a provider tile.
enum ProviderChipMode { cost, tint }

/// Rounded tile pairing a cost-tier or provider tint with a provider monogram.
///
/// Cost mode keys the background by [costTierFor]. Tint mode keys it by the
/// transport provider, which can differ from the vendor in [UnifiedModel.id].
class ProviderChip extends StatelessWidget {
  /// The model that decides both background (via cost tier) and provider
  /// monogram.
  final UnifiedModel model;

  /// Tile edge length in logical pixels.
  final double size;

  /// Cost colour for model rows, provider tint for identity rows.
  final ProviderChipMode mode;

  const ProviderChip({
    super.key,
    required this.model,
    this.size = 32,
    this.mode = ProviderChipMode.cost,
  });

  String get _monogram {
    return switch (model.provider) {
      ApiProviderType.openRouter => 'OR',
      ApiProviderType.openAi || ApiProviderType.chatGpt => 'OA',
      ApiProviderType.google => 'G',
      ApiProviderType.selfHosted => 'SH',
    };
  }

  Color _providerColor(BuildContext context) {
    final chroma = context.chroma;
    return switch (model.provider) {
      ApiProviderType.openRouter => chroma.pRouter,
      ApiProviderType.openAi || ApiProviderType.chatGpt => chroma.pOpenAI,
      ApiProviderType.google => chroma.pGoogle,
      ApiProviderType.selfHosted => chroma.pSelf,
    };
  }

  Color _bg(BuildContext context) {
    final chroma = context.chroma;
    switch (costTierFor(model)) {
      case CostTier.free:
        return chroma.costFree;
      case CostTier.budget:
        return chroma.costBudget;
      case CostTier.low:
        return chroma.costLow;
      case CostTier.mid:
        return chroma.costMid;
      case CostTier.high:
        return chroma.costHigh;
      case CostTier.premium:
        return chroma.costPremium;
      case CostTier.unknown:
        return chroma.costUnknown;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tinted = mode == ProviderChipMode.tint;
    final providerColor = _providerColor(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: tinted ? providerColor.withValues(alpha: .18) : _bg(context),
        borderRadius: BorderRadius.circular(
          tinted ? AppRadius.s : AppRadius.tile,
        ),
      ),
      alignment: Alignment.center,
      child: Text(
        _monogram,
        style: AppTypography.mono.copyWith(
          fontWeight: FontWeight.w700,
          fontSize: size * .34,
          color: tinted ? providerColor : context.chroma.canvas,
        ),
      ),
    );
  }
}
