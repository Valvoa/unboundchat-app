// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../providers/app_version_provider.dart';

/// Branded "UnboundChat $version - Made with care" footer rendered at the
/// bottom of the mobile settings hub and the desktop About category page.
class SettingsFooter extends ConsumerWidget {
  const SettingsFooter({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final versionAsync = ref.watch(appVersionProvider);
    final version = versionAsync.whenOrNull(data: (v) => v) ?? '';

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox.square(
              dimension: 44,
              child: Center(
                child: AnimatedUbLogo(
                  dimension: 28,
                  interactive: true,
                  semanticLabel: 'UnboundChat',
                ),
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              '${l10n.madeWithCare} · UnboundChat $version',
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textTertiary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
    );
  }
}
