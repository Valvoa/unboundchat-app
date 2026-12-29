// SPDX-License-Identifier: MIT
// Neutral hold-to-record presentation shared by composer surfaces.
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/typography.dart';
import '../open_rail/kit/composer_card_frame.dart';
import 'recording_indicators.dart';

/// The recording overlay UI inside the Open Rail composer card.
///
/// Pure presentation: every piece of state arrives as a plain value so the
/// widget can be driven by any recorder implementation.
class ComposerRecordingOverlay extends StatelessWidget {
  const ComposerRecordingOverlay({
    super.key,
    required this.amplitude,
    required this.elapsed,
    required this.cancelArmed,
    required this.slideOffset,
    this.onHorizontalDragUpdate,
    this.onHorizontalDragEnd,
  });

  /// Latest microphone amplitude, 0..1, for the waveform bars.
  final double amplitude;

  /// Elapsed recording time rendered as a mm:ss tabular timer.
  final Duration elapsed;

  /// True once the slide-to-cancel threshold has been crossed.
  final bool cancelArmed;

  /// Horizontal travel of the timer cluster, in logical pixels (<= 0).
  final double slideOffset;

  final GestureDragUpdateCallback? onHorizontalDragUpdate;
  final GestureDragEndCallback? onHorizontalDragEnd;

  /// Format recording duration as mm:ss
  static String formatDuration(int seconds) {
    final mins = seconds ~/ 60;
    final secs = seconds % 60;
    return '${mins.toString().padLeft(2, '0')}:${secs.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 8, 10, 12),
        child: ComposerCardFrame(
          focused: true,
          child: GestureDetector(
            onHorizontalDragUpdate: onHorizontalDragUpdate,
            onHorizontalDragEnd: onHorizontalDragEnd,
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 12, 8),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  AnimatedOpacity(
                    duration: AppMotion.accessible(context, AppMotion.fast),
                    opacity: cancelArmed ? 0.3 : 1.0,
                    child: Row(
                      children: [
                        Icon(
                          cancelArmed ? AppIcons.delete : AppIcons.close,
                          size: 16,
                          color: cancelArmed
                              ? context.chroma.danger
                              : context.chroma.textPrimary,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            cancelArmed
                                ? l10n.releaseToCancel
                                : l10n.slideToCancel,
                            style: AppTypography.note.copyWith(
                              color: cancelArmed
                                  ? context.chroma.danger
                                  : context.chroma.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Transform.translate(
                    offset: Offset(slideOffset, 0),
                    child: Row(
                      children: [
                        const PulsingRecordIndicator(),
                        const SizedBox(width: 8),
                        Text(
                          formatDuration(elapsed.inSeconds),
                          style: AppTypography.keyMono.copyWith(
                            color: context.chroma.danger,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: WaveformIndicator(amplitude: amplitude),
                        ),
                        const SizedBox(width: 8),
                        ExcludeSemantics(
                          child: Icon(
                            AppIcons.check,
                            color: context.chroma.textTertiary,
                            size: 20,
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
    );
  }
}
