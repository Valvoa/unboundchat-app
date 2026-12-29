// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/spacing.dart';
import '../../../l10n/app_localizations.dart';
import 'media_file_card.dart';

/// Logical edge of one draft tile, shared by the layout and by any decode
/// bound a host applies to [MediaDraftTile.thumbnail] so the two cannot drift.
const double mediaDraftTileExtent = 80;

/// One staged attachment, as plain presentation data.
///
/// Deliberately not a domain type: this tray renders a list of tiles and calls
/// back with an id, so the surfaces that own storage keep their types to
/// themselves.
@immutable
final class MediaDraftTile {
  const MediaDraftTile({
    required this.id,
    required this.onImageError,
    required this.label,
    required this.kindIcon,
    this.sizeBytes,
    this.thumbnail,
  });

  /// Stable identity of the staged file, echoed back by `onRemove`.
  final String id;

  /// The host reports decode failure without giving this view storage or log dependencies.
  final void Function(Object error, StackTrace? stack) onImageError;

  /// The file name shown to the user and read out by the remove control.
  final String label;

  /// Drawn when there is no [thumbnail] — while one loads, and when one
  /// cannot be produced at all.
  final IconData kindIcon;

  final int? sizeBytes;

  /// Already-bounded image for a picture tile. The host owns its decode size
  /// and its eviction; the tray only paints it.
  final ImageProvider<Object>? thumbnail;
}

/// Shared entrance for a newly staged file in either composer.
class MediaDraftEntrance extends StatelessWidget {
  const MediaDraftEntrance({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    tween: Tween(begin: AppMotion.reduce(context) ? 1 : 0, end: 1),
    duration: AppMotion.accessible(context, AppMotion.slow),
    curve: AppMotion.easeSpring,
    builder: (context, value, child) => Opacity(
      opacity: value.clamp(0, 1),
      child: Transform.translate(
        offset: Offset(0, 12 * (1 - value)),
        child: Transform.scale(scale: .8 + .2 * value, child: child),
      ),
    ),
    child: child,
  );
}

/// The strip of staged attachments above a composer's text field.
///
/// Mirrors the ordinary chat's attachment tiles: 80x80 rounded previews in a
/// horizontal strip, a remove chip per tile, extension and size for anything
/// that is not a picture.
class MediaDraftTray extends StatelessWidget {
  const MediaDraftTray({
    super.key,
    required this.drafts,
    required this.onRemove,
    this.enabled = true,
  });

  final List<MediaDraftTile> drafts;
  final ValueChanged<String> onRemove;

  /// False while the batch is being queued: the strip stays visible, but no
  /// tile can be removed out from under the send.
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    if (drafts.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: SizedBox(
        key: const ValueKey('hermes-media-draft-tray'),
        // The remove chip overhangs the tile, so the strip is taller than the
        // tile itself and the chip is never clipped by the scroll view.
        height: mediaDraftTileExtent + AppSpacing.m,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding:
              const EdgeInsets.symmetric(horizontal: AppSpacing.s) +
              const EdgeInsets.only(top: AppSpacing.s),
          itemCount: drafts.length,
          separatorBuilder: (_, _) => const SizedBox(width: AppSpacing.s),
          itemBuilder: (context, index) => MediaDraftEntrance(
            key: ValueKey(drafts[index].id),
            child: _MediaDraftTile(
              draft: drafts[index],
              onRemove: enabled ? () => onRemove(drafts[index].id) : null,
            ),
          ),
        ),
      ),
    );
  }
}

class _MediaDraftTile extends StatefulWidget {
  const _MediaDraftTile({required this.draft, required this.onRemove});

  final MediaDraftTile draft;
  final VoidCallback? onRemove;

  @override
  State<_MediaDraftTile> createState() => _MediaDraftTileState();
}

class _MediaDraftTileState extends State<_MediaDraftTile>
    with AutomaticKeepAliveClientMixin<_MediaDraftTile> {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final l10n = AppLocalizations.of(context)!;
    final draft = widget.draft;
    final onRemove = widget.onRemove;
    final size = formatMediaFileSize(draft.sizeBytes);
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Semantics(
          container: true,
          label: [draft.label, ?size].join(', '),
          child: ExcludeSemantics(
            child: Container(
              width: mediaDraftTileExtent,
              height: mediaDraftTileExtent,
              decoration: BoxDecoration(
                color: context.chroma.surfaceRaised,
                borderRadius: AppRadius.rM,
                border: Border.all(color: context.chroma.borderStrong),
              ),
              clipBehavior: Clip.antiAlias,
              child: draft.thumbnail == null
                  ? _KindFace(draft: draft, size: size)
                  : Image(
                      image: draft.thumbnail!,
                      fit: BoxFit.cover,
                      width: mediaDraftTileExtent,
                      height: mediaDraftTileExtent,
                      errorBuilder: (context, error, stack) {
                        draft.onImageError(error, stack);
                        return _KindFace(draft: draft, size: size);
                      },
                    ),
            ),
          ),
        ),
        PositionedDirectional(
          top: -AppSpacing.s,
          end: -AppSpacing.s,
          child: Semantics(
            button: true,
            enabled: onRemove != null,
            label: '${l10n.cancel}: ${draft.label}',
            child: InkResponse(
              key: ValueKey('media-draft-remove-${draft.id}'),
              onTap: onRemove,
              radius: AppSpacing.xl,
              child: SizedBox.square(
                // The visible chip matches the ordinary chat's 20px dot; the
                // transparent box around it is the real 44px target.
                dimension: 44,
                child: Center(
                  child: Container(
                    width: 20,
                    height: 20,
                    decoration: BoxDecoration(
                      color: context.chroma.dangerContainer,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: context.chroma.danger.withValues(alpha: 0.45),
                      ),
                    ),
                    child: Icon(
                      AppIcons.close,
                      size: 12,
                      color: onRemove == null
                          ? context.chroma.textDisabled
                          : context.chroma.danger,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// The non-picture face: kind icon, extension, human size.
class _KindFace extends StatelessWidget {
  const _KindFace({required this.draft, required this.size});

  final MediaDraftTile draft;
  final String? size;

  @override
  Widget build(BuildContext context) {
    final extension = mediaFileExtension(draft.label);
    final theme = Theme.of(context).textTheme;
    Widget line(String text, TextStyle? style) => SizedBox(
      width: mediaDraftTileExtent - AppSpacing.s,
      child: Text(
        text,
        maxLines: 1,
        textAlign: TextAlign.center,
        overflow: TextOverflow.ellipsis,
        style: style,
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
      child: Center(
        // Scaled down rather than clipped: a 200% text scale must not push the
        // caption out of a tile whose size is part of the composer's layout,
        // and scaling the whole face keeps icon and text in proportion.
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(draft.kindIcon, size: 28, color: context.chroma.accentInk),
              const SizedBox(height: AppSpacing.xs),
              if (extension != null)
                line(
                  extension,
                  theme.labelSmall?.copyWith(
                    fontWeight: FontWeight.bold,
                    color: context.chroma.textSecondary,
                  ),
                ),
              if (size != null)
                line(
                  size!,
                  theme.labelSmall?.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
