// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../hermes_history_import_controller.dart';
import '../../hermes_history_import_models.dart';
import '../screens/hermes_history_import_screen.dart';
import 'hermes_source_platform.dart';

/// A one-time contextual shortcut on pairing success. Discovery and the page
/// share one controller; entering the page never starts a second listing.
class HermesHistoryOffer extends ConsumerStatefulWidget {
  const HermesHistoryOffer({required this.gatewayId, super.key});
  final String gatewayId;

  @override
  ConsumerState<HermesHistoryOffer> createState() => _HermesHistoryOfferState();
}

class _HermesHistoryOfferState extends ConsumerState<HermesHistoryOffer> {
  String? _recorded;

  @override
  Widget build(BuildContext context) {
    final provider = hermesHistoryImportControllerProvider(widget.gatewayId);
    final state = ref.watch(provider);
    final controller = ref.read(provider.notifier);
    unawaited(controller.open());
    final checking =
        state.phase == HermesHistoryListPhase.loading || state.loadingMore;
    final count = state.selectable.length;
    final reason = state.phase == HermesHistoryListPhase.failed
        ? state.listTimedOut
              ? 'list_timeout'
              : 'list_failed'
        : count == 0
        ? 'none_selectable'
        : null;
    if (!checking && _recorded != (reason ?? 'shown')) {
      _recorded = reason ?? 'shown';
      controller.recordOffer(
        reason == null ? 'shown' : 'not_shown',
        reason: reason,
      );
    }
    final l = AppLocalizations.of(context)!;
    final c = context.chroma;
    if (checking) {
      return Semantics(
        liveRegion: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.l,
            vertical: AppSpacing.m,
          ),
          child: Row(
            children: [
              const PixelHopIndicator(scale: .6),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  l.hermesImportOfferChecking,
                  style: AppTypography.supporting.copyWith(
                    color: c.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }
    if (reason != null) return const SizedBox.shrink();
    final selectableState = HermesHistoryImportViewState(
      phase: HermesHistoryListPhase.ready,
      conversations: state.selectable.toList(),
    );
    final counts = selectableState.platformCounts;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: AppSpacing.l),
        SettingsCard(
          children: [
            Padding(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Semantics(
                    header: true,
                    child: Text(
                      l.hermesImportOfferTitle,
                      style: AppTypography.sectionTitle.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s),
                  Text(
                    l.hermesImportOfferBody(count),
                    style: AppTypography.controlValue.copyWith(
                      color: c.textSecondary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.m),
                  Wrap(
                    spacing: AppSpacing.l,
                    runSpacing: AppSpacing.xs,
                    children: [
                      for (final entry in counts.take(4))
                        Semantics(
                          label:
                              '${HermesSourcePlatform.label(l, entry.key)}, ${entry.value}',
                          excludeSemantics: true,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                HermesSourcePlatform.icon(entry.key),
                                size: 16,
                                color: c.textSecondary,
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              Text(
                                l.hermesImportFilterChip(
                                  HermesSourcePlatform.label(l, entry.key),
                                  entry.value,
                                ),
                                style: AppTypography.controlValue.copyWith(
                                  color: c.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      if (counts.length > 4)
                        Text(
                          '+${counts.length - 4}',
                          style: AppTypography.controlValue.copyWith(
                            color: c.textSecondary,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.m),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(AppIcons.lock, size: 14, color: c.textTertiary),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: Text(
                          l.hermesImportOfferPrivacy,
                          style: AppTypography.supporting.copyWith(
                            color: c.textTertiary,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.l),
                  CtaButton(
                    key: const ValueKey('hermes-history-offer-choose'),
                    variant: CtaVariant.secondary,
                    icon: AppIcons.history,
                    label: l.hermesImportOfferChoose,
                    onPressed: () {
                      controller.recordOffer('choose_tapped');
                      unawaited(
                        Navigator.of(context).push(
                          platformPageRoute<void>(
                            builder: (_) => HermesHistoryImportScreen(
                              gatewayId: widget.gatewayId,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(
            l.hermesImportOfferLater,
            style: AppTypography.supporting.copyWith(color: c.textSecondary),
          ),
        ),
      ],
    );
  }
}
