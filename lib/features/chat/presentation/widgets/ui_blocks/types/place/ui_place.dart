// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import '../../../../../../../core/errors/exceptions.dart';
import '../../../../../../../services/logging/app_logger.dart';
import '../../../../../../../services/logging/log_events.dart';
import '../../../../../../../services/logging/log_fields.dart';
import '../../../../../domain/ui_blocks/types/place/place.dart';
import '../../../assistant_remote_image.dart';
import '../../../message_link_opener.dart';
import '../../maps_launch.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// A factual card; remote photos use the same consent and loader as Markdown.
class UiPlaceCard extends StatelessWidget {
  const UiPlaceCard({super.key, required this.place, this.enabled = true});
  final UiPlace place;
  final bool enabled;
  @override
  Widget build(BuildContext context) => UiBlockShell(
    padding: EdgeInsets.zero,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Stack(
          children: [
            PlaceImage(place: place),
            PositionedDirectional(
              start: AppSpacing.m,
              top: AppSpacing.m,
              child: PlaceStatus(place: place),
            ),
            if (place.price != null)
              PositionedDirectional(
                end: AppSpacing.m,
                top: AppSpacing.m,
                child: PlaceBadge(label: place.price!),
              ),
          ],
        ),
        Padding(
          padding: UiBlockShell.contentPadding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                header: true,
                child: Text(place.name, style: AppTypography.rowTitle),
              ),
              const SizedBox(height: AppSpacing.xs),
              PlaceMeta(place: place),
              if (place.address != null) ...[
                const SizedBox(height: AppSpacing.s),
                Text(
                  place.address!,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.m),
              PlaceActions(place: place, enabled: enabled),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Uses the chat image consent control, or a neutral empty image.
class PlaceImage extends StatelessWidget {
  const PlaceImage({
    super.key,
    required this.place,
    this.thumbnail = false,
    this.thumbnailBytes,
    this.onLoaded,
  });
  final UiPlace place;
  final bool thumbnail;
  final Uint8List? thumbnailBytes;
  final ValueChanged<Uint8List>? onLoaded;
  @override
  Widget build(BuildContext context) {
    final url = place.image;
    if (thumbnail) {
      Widget placeholder() => ColoredBox(
        color: context.chroma.surfaceRaised,
        child: Icon(
          LucideIcons.image,
          size: 20,
          color: context.chroma.textTertiary,
        ),
      );
      // Consent stays readable in the expanded row. Only bytes already loaded
      // by that standard control can become a compact thumbnail.
      return ExcludeSemantics(
        child: ClipRRect(
          borderRadius: AppRadius.rS,
          child: SizedBox.square(
            dimension: 46,
            child: thumbnailBytes == null
                ? placeholder()
                : Image.memory(
                    thumbnailBytes!,
                    key: ValueKey('place-thumbnail:$url'),
                    fit: BoxFit.cover,
                    errorBuilder: (context, error, stack) {
                      AppLogger.instance.event(
                        LogEvents.chatImageRenderDegraded,
                        fields: {
                          'entityKind': LogValue.token('ui_place'),
                          'errorRuntimeType': LogValue.errorType(error),
                          'errorCode': LogValue.errorCode(
                            AppErrorCode.imageRenderFailed,
                          ),
                        },
                        error: error,
                      );
                      return placeholder();
                    },
                  ),
          ),
        ),
      );
    }
    if (url == null) {
      return Container(
        height: 124,
        width: double.infinity,
        decoration: BoxDecoration(
          gradient: RadialGradient(
            center: Alignment.topRight,
            radius: 1.5,
            colors: [
              context.chroma.surfaceRaised,
              context.chroma.chrome,
              context.chroma.canvas,
            ],
          ),
        ),
        child: Icon(LucideIcons.mapPin, color: context.chroma.textTertiary),
      );
    }
    final scaled = MediaQuery.textScalerOf(context).scale(200);
    final extent = scaled < 200 ? 200.0 : scaled;
    return SizedBox(
      height: extent,
      child: AssistantRemoteImage(
        imageUrl: url,
        placeholderWidth: double.infinity,
        placeholderHeight: extent,
        fit: BoxFit.cover,
        onLoaded: onLoaded,
      ),
    );
  }
}

/// A readable status or price badge over the image.
class PlaceBadge extends StatelessWidget {
  const PlaceBadge({super.key, required this.label, this.color});
  final String label;
  final Color? color;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.s,
      vertical: AppSpacing.xs,
    ),
    decoration: BoxDecoration(
      color: context.chroma.surface,
      borderRadius: AppRadius.rPill,
      border: Border.all(color: context.chroma.borderSubtle),
    ),
    child: Text(
      label,
      style: AppTypography.compactLabel.copyWith(
        color: color ?? context.chroma.textPrimary,
      ),
    ),
  );
}

/// Displays supplied opening information without guessing local hours.
class PlaceStatus extends StatelessWidget {
  const PlaceStatus({super.key, required this.place});
  final UiPlace place;
  @override
  Widget build(BuildContext context) {
    final open = place.open;
    if (open == null) return const SizedBox.shrink();
    final l = AppLocalizations.of(context)!;
    return PlaceBadge(
      label: open.now
          ? (open.until == null ? l.travelOpen : l.travelUntil(open.until!))
          : (open.opens == null ? l.travelClosed : l.travelOpens(open.opens!)),
      color: open.now ? context.chroma.success : context.chroma.textSecondary,
    );
  }
}

/// A compact line of known place facts.
class PlaceMeta extends StatelessWidget {
  const PlaceMeta({super.key, required this.place, this.showDistance = true});
  final UiPlace place;
  final bool showDistance;
  @override
  Widget build(BuildContext context) => Text(
    [
      if (place.category != null) place.category!,
      if (place.rating != null)
        '★ ${place.rating}${place.reviews == null ? '' : ' (${place.reviews})'}',
      if (place.price != null) place.price!,
      if (showDistance && place.distance != null) place.distance!,
    ].join(' · '),
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
    style: AppTypography.supporting.copyWith(
      color: context.chroma.textSecondary,
    ),
  );
}

/// Shares visible launch failure and timeout feedback across travel controls.
Future<void> openPlaceAction(
  BuildContext context,
  Future<bool> Function() action,
) async {
  final l = AppLocalizations.of(context)!;
  try {
    if (!await action() && context.mounted) {
      AppFeedback.error(context, l.travelLaunchFailed);
    }
  } catch (error) {
    if (context.mounted) {
      AppFeedback.error(
        context,
        error is TimeoutException
            ? l.travelLaunchUnknown
            : l.travelLaunchFailed,
      );
    }
  }
}

/// Compact card actions with shared launch feedback.
class PlaceActions extends StatelessWidget {
  const PlaceActions({
    super.key,
    required this.place,
    this.enabled = true,
    this.mapOnly = false,
  });
  final UiPlace place;
  final bool enabled, mapOnly;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    Widget action(
      String label,
      IconData icon, {
      VoidCallback? tap,
      Future<void> Function()? asyncTap,
      bool primary = false,
    }) => _PlaceAction(
      label: label,
      icon: icon,
      enabled: enabled,
      primary: primary,
      inline: mapOnly,
      tap: tap,
      asyncTap: asyncTap,
    );
    final map = action(
      l.travelMap,
      LucideIcons.map,
      asyncTap: () => openPlaceAction(
        context,
        () =>
            launchPlaceMap(place, platform: defaultTargetPlatform, web: kIsWeb),
      ),
    );
    if (mapOnly) return map;
    return Wrap(
      spacing: AppSpacing.s,
      runSpacing: AppSpacing.s,
      children: [
        if (place.hasDestination && !mapOnly)
          action(
            l.travelRoute,
            LucideIcons.navigation,
            primary: true,
            asyncTap: () => openPlaceAction(
              context,
              () => launchPlaceMap(
                place,
                platform: defaultTargetPlatform,
                web: kIsWeb,
                route: true,
              ),
            ),
          ),
        map,
        if (place.phone != null && !mapOnly)
          action(
            l.travelCall,
            LucideIcons.phone,
            asyncTap: () =>
                openPlaceAction(context, () => launchPlacePhone(place)),
          ),
        if (place.website != null && !mapOnly)
          action(
            l.travelSite,
            LucideIcons.externalLink,
            tap: () => openMessageLink(place.website!, context: context),
          ),
      ],
    );
  }
}

// Material separates the compact painted face from its padded touch target.
// Keep the async guard that the larger Interactive buttons provided.
class _PlaceAction extends StatefulWidget {
  const _PlaceAction({
    required this.label,
    required this.icon,
    required this.enabled,
    required this.primary,
    required this.inline,
    this.tap,
    this.asyncTap,
  });
  final String label;
  final IconData icon;
  final bool enabled, primary, inline;
  final VoidCallback? tap;
  final Future<void> Function()? asyncTap;

  @override
  State<_PlaceAction> createState() => _PlaceActionState();
}

class _PlaceActionState extends State<_PlaceAction> {
  bool _busy = false;

  Future<void> _activate() async {
    if (!widget.enabled || _busy) return;
    if (widget.tap case final tap?) {
      tap();
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.asyncTap!();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return TextButton(
      onPressed: widget.enabled && !_busy ? _activate : null,
      style: TextButton.styleFrom(
        foregroundColor: widget.inline
            ? c.accentInk
            : widget.primary
            ? c.onAccent
            : c.textPrimary,
        backgroundColor: widget.inline
            ? null
            : widget.primary
            ? c.accent
            : c.surfaceRaised,
        disabledForegroundColor: c.textDisabled,
        textStyle: AppTypography.pillLabel,
        padding: EdgeInsets.symmetric(
          horizontal: widget.inline ? AppSpacing.xs : AppSpacing.m,
          vertical: widget.inline ? 0 : AppSpacing.s,
        ),
        minimumSize: Size.zero,
        tapTargetSize: MaterialTapTargetSize.padded,
        visualDensity: VisualDensity.standard,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.tile),
        ),
        side: widget.inline
            ? BorderSide.none
            : BorderSide(color: widget.primary ? c.accent : c.borderSubtle),
        splashFactory: NoSplash.splashFactory,
        animationDuration: AppMotion.reduce(context)
            ? Duration.zero
            : AppMotion.fast,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(widget.icon, size: widget.inline ? 14 : 16),
          const SizedBox(width: AppSpacing.xs),
          Text(widget.label, style: AppTypography.pillLabel),
        ],
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) => UiPlaceCard(
  place: (args.block as UiPlaceBlock).place,
  enabled: args.enabled,
);
