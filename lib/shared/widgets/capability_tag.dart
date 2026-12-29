// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'package:unboundchat/core/config/app_chroma.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';

/// Semantic visual variant for a [CapabilityTag].
enum CapabilityTagVariant {
  /// Default — raised surface, secondary text, subtle border. Use for neutral tags
  /// like LOCAL.
  neutral,

  /// Accent capability or selected state.
  accent,

  /// Vision — accent container with accent ink. Borderless.
  vision,

  /// Reasoning — same colorway as [vision].
  reasoning,

  /// ZDR — success container and ink. Borderless.
  zdr,

  /// Free — same colorway as [zdr].
  free,

  /// Positive status.
  ok,

  /// Pro — warning container and ink. Borderless.
  pro,

  /// Missing or unavailable status.
  bad,
}

/// Compact JetBrains-Mono badge used in the model picker rows.
///
/// JetBrains Mono medium, compact padding, and semantic ink/container roles.
class CapabilityTag extends StatelessWidget {
  final String label;
  final CapabilityTagVariant variant;

  const CapabilityTag({
    super.key,
    required this.label,
    this.variant = CapabilityTagVariant.neutral,
  });

  ({Color bg, Color fg, Color? border}) _colors(BuildContext context) {
    final chroma = context.chroma;
    switch (variant) {
      case CapabilityTagVariant.neutral:
        return (
          bg: chroma.surfaceRaised,
          fg: chroma.textSecondary,
          border: chroma.borderSubtle,
        );
      case CapabilityTagVariant.vision:
      case CapabilityTagVariant.reasoning:
      case CapabilityTagVariant.accent:
        return (bg: chroma.accentContainer, fg: chroma.accentInk, border: null);
      case CapabilityTagVariant.zdr:
      case CapabilityTagVariant.free:
      case CapabilityTagVariant.ok:
        return (bg: chroma.successContainer, fg: chroma.success, border: null);
      case CapabilityTagVariant.pro:
        return (bg: chroma.warningContainer, fg: chroma.warning, border: null);
      case CapabilityTagVariant.bad:
        return (bg: chroma.dangerContainer, fg: chroma.danger, border: null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = _colors(context);
    final language = Localizations.localeOf(context).languageCode;
    // Dart's simple uppercase needs dotted-I and sharp-s expansion here.
    final displayLabel =
        (language == 'tr' || language == 'az'
                ? label.replaceAll('i', 'İ').replaceAll('ı', 'I')
                : label)
            .replaceAll('ß', 'SS')
            .toUpperCase();
    return Semantics(
      label: label,
      child: ExcludeSemantics(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
          decoration: BoxDecoration(
            color: c.bg,
            borderRadius: AppRadius.rXS,
            border: c.border == null
                ? null
                : Border.all(color: c.border!, width: 1),
          ),
          child: Text(
            displayLabel,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.tagMono.copyWith(color: c.fg),
          ),
        ),
      ),
    );
  }
}
