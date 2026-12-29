// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../shared/widgets/open_rail/kit/radio_card.dart';
import '../../../data/providers/render_mode_provider.dart';
import '../settings_card.dart';
import '../settings_row.dart';

/// Mounted by Advanced settings only in developer mode.
class RenderModeSection extends ConsumerWidget {
  const RenderModeSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    final preference = ref.watch(renderModeProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.renderModeTitle),
        SettingsCard(
          children: [
            Padding(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Text(
                l10n.renderModeDescription,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
            preference.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, stack) {
                AppLogger.instance.event(
                  LogEvents.uiSectionUnavailable,
                  fields: {
                    'entityKind': LogValue.token('render_mode_section'),
                    'errorRuntimeType': LogValue.errorType(error),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.asyncReadFailed,
                    ),
                  },
                  error: error,
                );
                return SettingsRow(
                  icon: AppIcons.tune,
                  title: l10n.errorBoundaryTitle,
                  subtitle: l10n.retry,
                  onTap: () => ref.invalidate(renderModeProvider),
                );
              },
              data: (mode) => Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Column(
                  children: [
                    for (final choice in AndroidRenderMode.values) ...[
                      RadioCard<AndroidRenderMode>(
                        value: choice,
                        groupValue: mode,
                        title: choice == AndroidRenderMode.texture
                            ? l10n.renderModeTexture
                            : l10n.renderModeSurface,
                        onChanged: (value) => ref
                            .read(renderModeProvider.notifier)
                            .setMode(value),
                      ),
                      if (choice != AndroidRenderMode.values.last)
                        const SizedBox(height: AppSpacing.s),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
