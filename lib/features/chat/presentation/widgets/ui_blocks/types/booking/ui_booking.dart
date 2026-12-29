// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../providers/chat_providers.dart' show chatNowProvider;
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/utils/guarded_action.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import '../../../../../domain/ui_blocks/types/booking/booking.dart';
import '../../../../../domain/ui_blocks/types/place/place.dart';
import '../../../message_link_opener.dart';
import '../../maps_launch.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../place/ui_place.dart' show openPlaceAction;
import '../tabs/inline_answer.dart';
import 'travel_parts.dart';
import 'travel_date.dart';

/// One reservation: only supplied facts and actions are shown.
class UiBooking extends ConsumerWidget {
  const UiBooking({super.key, required this.block, this.enabled = true});
  final UiBookingBlock block;
  final bool enabled;

  Future<void> _copy(BuildContext context) async {
    final copied = await runGuardedAction<bool>(
      context,
      event: LogEvents.uiActionFailed,
      within: InteractionBudgets.storage,
      failureMessage: (l) => l.hermesCopyFailed,
      action: () async {
        await Clipboard.setData(ClipboardData(text: block.code!));
        return true;
      },
    );
    if (copied == true && context.mounted) {
      AppFeedback.show(
        context,
        message: AppLocalizations.of(context)!.copiedToClipboard,
        level: FeedbackLevel.success,
      );
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l = AppLocalizations.of(context)!;
    final now = ref.watch(chatNowProvider);
    String date(String source) => travelDateLabel(context, source, now);
    final place = UiPlace(
      name: block.title!,
      address: block.address,
      phone: block.phone,
    );
    final icon = switch (block.kind) {
      UiBookingKind.hotel => LucideIcons.bed,
      UiBookingKind.restaurant => LucideIcons.utensils,
      UiBookingKind.car => LucideIcons.car,
      UiBookingKind.flight => LucideIcons.plane,
      UiBookingKind.train => LucideIcons.train,
      UiBookingKind.bus => LucideIcons.bus,
      UiBookingKind.ferry => LucideIcons.ship,
      UiBookingKind.event => LucideIcons.calendar,
      _ => LucideIcons.ticket,
    };
    return UiBlockShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TravelTile(icon: icon),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.s,
                      runSpacing: AppSpacing.xs,
                      children: [
                        Semantics(
                          header: true,
                          child: Text(
                            block.title!,
                            style: AppTypography.rowTitle,
                          ),
                        ),
                        if (block.status != UiBookingStatus.unknown)
                          travelStatus(context, block.status.name),
                      ],
                    ),
                    if (block.provider != null &&
                        !RegExp(
                          '^${RegExp.escape(block.provider!)}'
                          r'(?:$|[\s·:—–-])',
                          caseSensitive: false,
                        ).hasMatch(block.title!))
                      Text(block.provider!, style: AppTypography.supporting),
                  ],
                ),
              ),
            ],
          ),
          if (block.start != null)
            TravelDetail(
              icon: LucideIcons.calendar,
              text: block.kind == UiBookingKind.hotel
                  ? '${l.paperworkCheckIn} · ${date(block.start!)}${block.end == null ? '' : ' → ${l.paperworkCheckOut} · ${date(block.end!)}'}'
                  : '${date(block.start!)}${block.end == null ? '' : ' → ${date(block.end!)}'}',
            ),
          if (block.guests != null || block.price != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
              child: Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.s,
                children: [
                  if (block.guests != null)
                    travelFact(context, l.paperworkGuests, '${block.guests}'),
                  if (block.price != null)
                    Text(block.price!, style: AppTypography.controlLabel),
                ],
              ),
            ),
          if (block.code != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TravelAction(
                key: const ValueKey('booking-copy'),
                label: block.code!,
                semanticLabel: '${l.copy} ${block.code}',
                icon: LucideIcons.copy,
                mono: true,
                enabled: enabled,
                onTap: () => _copy(context),
              ),
            ),
          if (block.address != null)
            TravelDetail(icon: LucideIcons.mapPin, text: block.address!),
          if (block.phone != null)
            TravelDetail(icon: LucideIcons.phone, text: block.phone!),
          if (block.notes != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
              child: UiInlineAnswer(block.notes!),
            ),
          if (block.address != null || block.phone != null || block.url != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.m),
              child: Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.s,
                children: [
                  if (block.address != null)
                    TravelAction(
                      label: l.travelMap,
                      icon: LucideIcons.map,
                      enabled: enabled,
                      onTap: () => openPlaceAction(
                        context,
                        () => launchPlaceMap(
                          place,
                          platform: defaultTargetPlatform,
                          web: kIsWeb,
                        ),
                      ),
                    ),
                  if (block.phone != null)
                    TravelAction(
                      label: l.travelCall,
                      icon: LucideIcons.phone,
                      enabled: enabled,
                      onTap: () => openPlaceAction(
                        context,
                        () => launchPlacePhone(place),
                      ),
                    ),
                  if (block.url != null)
                    TravelAction(
                      label: l.paperworkOpen,
                      icon: LucideIcons.externalLink,
                      enabled: enabled,
                      onTap: () async =>
                          openMessageLink(block.url!, context: context),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiBooking(block: args.block as UiBookingBlock, enabled: args.enabled);
