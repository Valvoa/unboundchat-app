// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';

/// `m:ss`, the time format every audio timeline in chat uses.
String formatAudioPosition(Duration duration) {
  final secs = duration.inSeconds % 60;
  return '${duration.inMinutes}:${secs.toString().padLeft(2, '0')}';
}

/// Slider value for screen readers: the time the thumb points at. It changes
/// once a second, where the default percentage changes on nearly every frame
/// of a short recording and keeps the accessibility tree busy throughout.
SemanticFormatterCallback audioPositionSemantics(Duration duration) =>
    (value) => formatAudioPosition(duration * value);

/// Screen-reader contract of a voice or audio play control.
///
/// The control names the action a tap takes, so it follows the playback
/// state. It is a polite live region only while playing or once that state
/// has changed on screen: starting, pausing and finishing are announced once
/// each, and an idle recording that scrolls into view announces nothing.
/// Position and length stay plain nodes, so they are never announced every
/// second.
class AudioPlayButtonSemantics extends StatefulWidget {
  const AudioPlayButtonSemantics({
    super.key,
    required this.playing,
    required this.onPressed,
    required this.child,
  });

  final bool playing;
  final VoidCallback? onPressed;

  /// The visual button; its own semantics are replaced by this control's.
  final Widget child;

  @override
  State<AudioPlayButtonSemantics> createState() =>
      _AudioPlayButtonSemanticsState();
}

class _AudioPlayButtonSemanticsState extends State<AudioPlayButtonSemantics> {
  bool _stateChanged = false;

  @override
  void didUpdateWidget(covariant AudioPlayButtonSemantics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.playing != widget.playing) _stateChanged = true;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      button: true,
      enabled: widget.onPressed != null,
      // A player that replaces the tapped placeholder may first appear
      // already playing; that start is still a state change to announce.
      liveRegion: _stateChanged || widget.playing,
      label: widget.playing ? l10n.hermesPause : l10n.hermesPlay,
      onTap: widget.onPressed,
      // A tooltip on the visual button would name the control a second time.
      excludeSemantics: true,
      child: widget.child,
    );
  }
}

/// Shared audio chrome; acquiring a playable source belongs to the caller.
class AudioMessagePlaceholder extends StatelessWidget {
  const AudioMessagePlaceholder({
    super.key,
    required this.playButton,
    required this.contentColor,
    this.sending = false,
  });
  final Widget playButton;
  final Color contentColor;

  /// The outbound recording is being sent; playback waits for delivery.
  final bool sending;
  @override
  Widget build(BuildContext context) {
    if (sending) {
      final label = AppLocalizations.of(context)!.sending;
      return Semantics(
        liveRegion: true,
        label: label,
        excludeSemantics: true,
        child: Container(
          constraints: const BoxConstraints(maxWidth: 240),
          padding: const EdgeInsets.all(AppSpacing.s),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.schedule, color: contentColor),
              const SizedBox(width: AppSpacing.s),
              Flexible(
                child: Text(
                  label,
                  style: AppTypography.supporting.copyWith(color: contentColor),
                ),
              ),
            ],
          ),
        ),
      );
    }
    final sliderInactiveColor = contentColor.withValues(alpha: 0.3);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      constraints: const BoxConstraints(maxWidth: 240),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Play button with hover effect
          playButton,
          const SizedBox(width: 8),
          // Placeholder progress bar. Nothing is loaded yet, so a disabled
          // slider at zero and an unknown length would only read as
          // "0:00, --:--" beside Play.
          Expanded(
            child: ExcludeSemantics(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SliderTheme(
                    data: SliderThemeData(
                      trackHeight: 3,
                      thumbShape: const RoundSliderThumbShape(
                        enabledThumbRadius: 5,
                      ),
                      overlayShape: const RoundSliderOverlayShape(
                        overlayRadius: 12,
                      ),
                      activeTrackColor: contentColor,
                      inactiveTrackColor: sliderInactiveColor,
                      thumbColor: contentColor,
                      overlayColor: contentColor.withValues(alpha: 0.2),
                      // Disabled state colors (when onChanged is null)
                      disabledThumbColor: contentColor,
                      disabledActiveTrackColor: contentColor,
                      disabledInactiveTrackColor: sliderInactiveColor,
                    ),
                    child: const Slider(
                      value: 0.0,
                      onChanged: null, // Disabled until initialized
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        // Nothing has played and the length is unknown, so
                        // "0:00" would read as an empty recording. The empty
                        // label keeps the row the loaded player fills.
                        Text(
                          '',
                          style: TextStyle(
                            color: contentColor,
                            fontSize: 11,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                        Text(
                          '--:--',
                          style: TextStyle(
                            color: contentColor,
                            fontSize: 11,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
