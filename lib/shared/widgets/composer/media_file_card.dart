// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/spacing.dart';

/// Widest a file card is allowed to grow.
///
/// A file name is dynamic text, so the card is flexible rather than fixed —
/// but a transcript row that ran the full width of a tablet would read as a
/// banner instead of an attachment. This is the same order of magnitude as the
/// inline picture box, so a file and a photo sit in one column.
const double mediaFileCardMaximumWidth = 300;

/// Smallest side of the card's touch target.
const double mediaFileCardMinimumHeight = 56;

/// The upper-case extension of [label], or null when it has none.
///
/// Public because the composer tray and the transcript's file card must agree
/// on what `report.tar.gz` is called; two private copies drifted once already.
String? mediaFileExtension(String label) {
  final dot = label.lastIndexOf('.');
  if (dot <= 0 || dot == label.length - 1) return null;
  return label.substring(dot + 1).toUpperCase();
}

/// Human-readable byte size, in the units the ordinary chat's attachment
/// tiles already use. Null for an unknown or negative size.
String? formatMediaFileSize(int? bytes) {
  if (bytes == null || bytes < 0) return null;
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// One stored file, drawn as a card: type glyph, name, `PDF · 2.0 KB`.
///
/// Plain presentation data on purpose. The surfaces that own storage keep
/// their domain types to themselves and hand this widget a name, an icon and a
/// byte count, which is what lets the Hermes transcript reuse it without
/// reaching across the kernel's import ban.
class MediaFileCard extends StatelessWidget {
  const MediaFileCard({
    super.key,
    required this.name,
    required this.icon,
    this.sizeBytes,
    this.progress,
    this.enabled = true,
    this.onTap,
    this.onLongPress,
  });

  /// The file name as the sender wrote it.
  final String name;

  /// Type glyph, normally from `iconForMediaFile`.
  final IconData icon;

  final int? sizeBytes;

  /// Transfer completion in `0..1`, or null when nothing is in flight. A
  /// negative value means "in flight, amount unknown".
  final double? progress;

  /// False while the file cannot be acted on. The card stays legible — it is
  /// the only place the name appears — but dims and stops calling back.
  final bool enabled;

  /// Called with the gesture's global position so a host can anchor a menu
  /// exactly where the finger was.
  final void Function(Offset globalPosition)? onTap;
  final void Function(Offset globalPosition)? onLongPress;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final text = Theme.of(context).textTheme;
    final extension = mediaFileExtension(name);
    final size = formatMediaFileSize(sizeBytes);
    final detail = <String>[?extension, ?size].join(' · ');
    final tapping = enabled ? onTap : null;
    final holding = enabled ? onLongPress : null;

    // Non-pointer activation has no gesture location. Resolve it when invoked
    // so menus stay anchored to the card after scrolling or relayout.
    Offset cardCenter() {
      final box = context.findRenderObject()! as RenderBox;
      return box.localToGlobal(box.size.center(Offset.zero));
    }

    return FocusableActionDetector(
      enabled: tapping != null || holding != null,
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
        SingleActivator(LogicalKeyboardKey.f10, shift: true):
            _OpenMediaFileMenuIntent(),
        SingleActivator(LogicalKeyboardKey.contextMenu):
            _OpenMediaFileMenuIntent(),
      },
      actions: {
        if (tapping != null)
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              tapping(cardCenter());
              return null;
            },
          ),
        if (holding != null)
          _OpenMediaFileMenuIntent: CallbackAction<_OpenMediaFileMenuIntent>(
            onInvoke: (_) {
              holding(cardCenter());
              return null;
            },
          ),
      },
      child: Semantics(
        button: tapping != null || holding != null,
        enabled: enabled,
        label: detail.isEmpty ? name : '$name, $detail',
        excludeSemantics: true,
        onTap: tapping == null ? null : () => tapping(cardCenter()),
        onLongPress: holding == null ? null : () => holding(cardCenter()),
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: mediaFileCardMaximumWidth,
            minHeight: mediaFileCardMinimumHeight,
          ),
          // A plain gesture detector rather than an `InkWell`: the menu is
          // anchored at the finger, and `InkWell` reports a long press without a
          // position. It is also how the inline picture beside this card
          // already listens.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: tapping == null
                ? null
                : (details) => tapping(details.globalPosition),
            onLongPressStart: holding == null
                ? null
                : (details) => holding(details.globalPosition),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: chroma.surfaceRaised,
                borderRadius: AppRadius.rM,
              ),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.s),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _Glyph(icon: icon, enabled: enabled),
                    const SizedBox(width: AppSpacing.m),
                    Flexible(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.bodyMedium?.copyWith(
                              color: enabled
                                  ? chroma.textPrimary
                                  : chroma.textDisabled,
                            ),
                          ),
                          if (detail.isNotEmpty)
                            Text(
                              detail,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: text.labelSmall?.copyWith(
                                color: enabled
                                    ? chroma.textTertiary
                                    : chroma.textDisabled,
                              ),
                            ),
                          if (progress != null)
                            Padding(
                              padding: const EdgeInsets.only(
                                top: AppSpacing.xs,
                              ),
                              child: ClipRRect(
                                borderRadius: AppRadius.rXS,
                                child: LinearProgressIndicator(
                                  minHeight: 3,
                                  backgroundColor: chroma.borderSubtle,
                                  color: chroma.accent,
                                  // An unknown amount is an unbounded ticker;
                                  // reduced motion keeps the same bar and the
                                  // same meaning without ever starting one.
                                  value: progress! >= 0
                                      ? progress!.clamp(0, 1)
                                      : (AppMotion.reduce(context) ? 0 : null),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OpenMediaFileMenuIntent extends Intent {
  const _OpenMediaFileMenuIntent();
}

/// The tinted rounded square the type glyph sits in.
class _Glyph extends StatelessWidget {
  const _Glyph({required this.icon, required this.enabled});

  final IconData icon;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Container(
      width: 40,
      height: 40,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: enabled ? chroma.accentContainer : chroma.surfaceInteractive,
        borderRadius: AppRadius.rS,
      ),
      child: Icon(
        icon,
        size: 20,
        color: enabled ? chroma.accentInk : chroma.textDisabled,
      ),
    );
  }
}
