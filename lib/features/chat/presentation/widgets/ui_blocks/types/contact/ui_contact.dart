// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/utils/guarded_action.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/booking/travel_fields.dart';
import '../../../../../domain/ui_blocks/types/contact/contact.dart';
import '../../../../../domain/ui_blocks/types/place/place.dart';
import '../../../message_link_opener.dart';
import '../../maps_launch.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';
import '../booking/travel_parts.dart';
import '../place/ui_place.dart' show openPlaceAction;

/// A local initials tile and a readable row for each sourced contact method.
class UiContact extends StatelessWidget {
  const UiContact({super.key, required this.block, this.enabled = true});
  final UiContactBlock block;
  final bool enabled;
  Future<void> _copy(BuildContext context, String value) async {
    final copied = await runGuardedAction<bool>(
      context,
      event: LogEvents.uiActionFailed,
      within: InteractionBudgets.storage,
      failureMessage: (l) => l.hermesCopyFailed,
      action: () async {
        await Clipboard.setData(ClipboardData(text: value));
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
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final words = block.name.split(RegExp(r'\s+'));
    final initials = [
      words.first,
      if (words.length > 1) words.last,
    ].map((word) => word.characters.first).join().toUpperCase();
    final place = UiPlace(name: block.name, address: block.address);
    Future<void> call(String phone) => openPlaceAction(
      context,
      () => launchPlacePhone(UiPlace(name: block.name, phone: phone)),
    );
    Future<void> map() => openPlaceAction(
      context,
      () => launchPlaceMap(place, platform: defaultTargetPlatform, web: kIsWeb),
    );
    Future<void> openLink(String url) async =>
        openMessageLink(url, context: context);
    Widget row(
      IconData icon,
      String text,
      Future<void> Function() onTap, {
      String? copy,
    }) => _ContactRow(
      icon: icon,
      text: text,
      onTap: enabled ? onTap : null,
      onLongPress: enabled && copy != null ? () => _copy(context, copy) : null,
    );
    Widget action(
      String label,
      IconData icon,
      Future<void> Function() onTap, {
      String? semanticLabel,
    }) => TravelAction(
      label: label,
      icon: icon,
      enabled: enabled,
      onTap: onTap,
      semanticLabel: semanticLabel,
    );
    return UiBlockShell(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TravelTile(initials: initials),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(block.name, style: AppTypography.rowTitle),
                    ),
                    if (block.role != null || block.org != null)
                      Text(
                        [block.role, block.org].whereType<String>().join(' · '),
                        style: AppTypography.supporting,
                      ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          for (final phone in block.phones)
            row(
              LucideIcons.phone,
              '${phone.label == null ? '' : '${phone.label} · '}${phone.number}',
              () => call(phone.number),
              copy: phone.number,
            ),
          for (final email in block.emails)
            row(
              LucideIcons.mail,
              email,
              () => openLink(Uri(scheme: 'mailto', path: email).toString()),
              copy: email,
            ),
          if (block.address != null)
            row(LucideIcons.mapPin, block.address!, map, copy: block.address),
          if (block.url != null)
            row(LucideIcons.globe, block.url!, () => openLink(block.url!)),
          if (block.hours != null || block.note != null)
            TravelDetail(
              icon: block.hours != null ? LucideIcons.clock : LucideIcons.info,
              text: [block.hours, block.note].whereType<String>().join(' · '),
            ),
          if (block.phones.isNotEmpty ||
              block.whatsapp != null ||
              block.emails.isNotEmpty ||
              block.address != null ||
              block.url != null)
            Padding(
              padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
              child: Wrap(
                spacing: AppSpacing.s,
                runSpacing: 0,
                children: [
                  if (block.phones.isNotEmpty)
                    action(
                      l.travelCall,
                      LucideIcons.phone,
                      () => call(block.phones.first.number),
                    ),
                  if (block.whatsapp != null)
                    Tooltip(
                      message: '${l.paperworkWhatsapp} · ${block.whatsapp}',
                      child: action(
                        l.paperworkWhatsappAction,
                        LucideIcons.messageCircle,
                        () => openLink(
                          travelWhatsapp(block.whatsapp!).toString(),
                        ),
                        semanticLabel:
                            '${l.paperworkWhatsapp} ${block.whatsapp}',
                      ),
                    ),
                  if (block.emails.isNotEmpty)
                    action(
                      l.email,
                      LucideIcons.mail,
                      () => openLink(
                        Uri(
                          scheme: 'mailto',
                          path: block.emails.first,
                        ).toString(),
                      ),
                    ),
                  if (block.address != null)
                    action(l.travelMap, LucideIcons.map, map),
                  if (block.url != null)
                    action(
                      l.paperworkOpen,
                      LucideIcons.externalLink,
                      () => openLink(block.url!),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// Secondary links stay compact; the primary actions below retain 44px targets.
class _ContactRow extends StatelessWidget {
  const _ContactRow({
    required this.icon,
    required this.text,
    this.onTap,
    this.onLongPress,
  });
  final IconData icon;
  final String text;
  final Future<void> Function()? onTap, onLongPress;
  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    enabled: onTap != null,
    child: InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      borderRadius: AppRadius.rS,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: AppSpacing.xl),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs / 2),
          child: Row(
            children: [
              ExcludeSemantics(
                child: Icon(
                  icon,
                  size: 16,
                  color: context.chroma.textSecondary,
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text(
                  text,
                  style: AppTypography.settingsTitle.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiContact(block: args.block as UiContactBlock, enabled: args.enabled);
