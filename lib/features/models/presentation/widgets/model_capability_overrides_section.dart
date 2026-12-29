// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../data/capabilities/model_capability_resolver.dart';
import '../../data/repositories/model_repository.dart';
import '../../domain/model_capability.dart';

/// Per-model Auto/On/Off choices for input capabilities.
///
/// Controlled: the model settings sheet owns the pending choices and saves
/// them with the rest of the model's settings. Only inputs the provider's
/// transport can carry are offered.
class ModelCapabilityOverridesSection extends StatelessWidget {
  const ModelCapabilityOverridesSection({
    super.key,
    required this.model,
    required this.overrides,
    required this.onChanged,
  });

  final UnifiedModel model;

  /// Explicit choices; a missing capability means Auto.
  final Map<ModelCapability, bool> overrides;

  /// Called with null to return a capability to Auto.
  final void Function(ModelCapability capability, bool? value) onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final offered = ModelCapabilityResolver.transportCapabilities(
      model.provider,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          header: true,
          child: Text(
            l10n.modelCapabilitiesTitle,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w500,
              color: context.chroma.textPrimary,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l10n.modelCapabilitiesDescription,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 12,
            color: context.chroma.textTertiary,
          ),
        ),
        for (final capability in ModelCapability.values)
          if (offered.contains(capability)) ...[
            const SizedBox(height: AppSpacing.m),
            _CapabilityRow(
              label: _label(l10n, capability),
              caption: _caption(l10n, capability),
              value: overrides[capability],
              onChanged: (value) => onChanged(capability, value),
            ),
          ],
      ],
    );
  }

  static String _label(AppLocalizations l10n, ModelCapability capability) =>
      switch (capability) {
        ModelCapability.vision => l10n.modelCapabilityImages,
        ModelCapability.audio => l10n.modelCapabilityAudio,
        ModelCapability.files => l10n.modelCapabilityDocuments,
        ModelCapability.tools => l10n.modelCapabilityTools,
      };

  /// What Auto currently means, so the user can tell whether an override is
  /// needed at all.
  String? _caption(AppLocalizations l10n, ModelCapability capability) {
    final resolution = model.capabilities;
    if (resolution == null) return null;
    if (resolution.decisionFor(capability)?.source ==
        CapabilitySource.learnedRejection) {
      return l10n.modelCapabilityLearnedRejection;
    }
    final detected = resolution.detected[capability];
    if (detected == null) return null;
    return detected.supported
        ? l10n.modelCapabilityDetectedSupported
        : l10n.modelCapabilityDetectedUnsupported;
  }
}

class _CapabilityRow extends StatelessWidget {
  const _CapabilityRow({
    required this.label,
    required this.caption,
    required this.value,
    required this.onChanged,
  });

  final String label;
  final String? caption;
  final bool? value;
  final ValueChanged<bool?> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final options = <(bool?, String)>[
      (null, l10n.modelCapabilityAuto),
      (true, l10n.modelCapabilityOn),
      (false, l10n.off),
    ];
    return SizedBox(
      width: double.infinity,
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: AppSpacing.s,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 13,
                  color: context.chroma.textPrimary,
                ),
              ),
              if (caption case final caption?)
                Text(
                  caption,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 11,
                    color: context.chroma.textTertiary,
                  ),
                ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.spaceEvenly,
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.s,
            children: [
              for (final option in options)
                Interactive(
                  style: InteractiveStyle.pill,
                  active: value == option.$1,
                  semanticSelected: value == option.$1,
                  onTap: () => onChanged(option.$1),
                  semanticLabel: l10n.modelCapabilityOptionSemantics(
                    label,
                    option.$2,
                  ),
                  child: Text(
                    option.$2,
                    style: const TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
