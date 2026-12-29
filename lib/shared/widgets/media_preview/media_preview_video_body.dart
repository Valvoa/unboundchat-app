// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/app_icons.dart';
import '../../../core/config/spacing.dart';
import '../../../core/config/typography.dart';
import '../../../l10n/app_localizations.dart';
import 'media_preview_video.dart';

/// One video, with the smallest chrome that is still a player.
///
/// Play/pause, a scrub bar, elapsed and total. It pauses when the route stops
/// being the visible one and when the app leaves the foreground, and it
/// disposes its handle on the way out — the handle owns the only reference to
/// the leased plaintext file, so leaving it running would keep that file
/// alive after the reader closed the preview.
class MediaPreviewVideoBody extends StatefulWidget {
  const MediaPreviewVideoBody({
    super.key,
    required this.filePath,
    required this.handleFactory,
    this.onUnavailable,
  });

  final String filePath;
  final MediaPreviewVideoHandleFactory handleFactory;

  /// Called once when the source cannot be opened.
  final VoidCallback? onUnavailable;

  @override
  State<MediaPreviewVideoBody> createState() => _MediaPreviewVideoBodyState();
}

class _MediaPreviewVideoBodyState extends State<MediaPreviewVideoBody>
    with WidgetsBindingObserver {
  late final MediaPreviewVideoHandle _handle;
  bool _reportedUnavailable = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _handle = widget.handleFactory(widget.filePath);
    _handle.state.addListener(_onState);
    unawaited(_handle.initialize());
  }

  void _onState() {
    if (!mounted) return;
    if (_handle.state.value.failed && !_reportedUnavailable) {
      _reportedUnavailable = true;
      widget.onUnavailable?.call();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) unawaited(_handle.pause());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _handle.state.removeListener(_onState);
    // The route popped, or the body was replaced. Pausing first is not
    // decoration: disposing the handle is what releases the leased plaintext
    // file, and a player still running on it would be doing so after the
    // reader closed the preview. The pause is deliberately not done in
    // `deactivate`, where a handle that publishes synchronously would mark
    // this subtree dirty in the middle of the framework's own teardown.
    unawaited(_handle.pause().then((_) => _handle.dispose()));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return ValueListenableBuilder<MediaPreviewVideoState>(
      valueListenable: _handle.state,
      builder: (context, state, _) {
        if (state.failed) {
          return Center(
            child: Text(
              l10n.hermesMediaUnavailable,
              style: AppTypography.supporting.copyWith(
                color: chroma.textSecondary,
              ),
            ),
          );
        }
        return Column(
          children: [
            Expanded(
              child: Center(
                child: state.ready
                    ? AspectRatio(
                        aspectRatio: state.aspectRatio,
                        child: FittedBox(
                          fit: BoxFit.contain,
                          child: SizedBox(
                            width: state.aspectRatio * 100,
                            height: 100,
                            child: _handle.buildSurface(context),
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
            _controls(context, state, l10n),
          ],
        );
      },
    );
  }

  Widget _controls(
    BuildContext context,
    MediaPreviewVideoState state,
    AppLocalizations l10n,
  ) {
    final chroma = context.chroma;
    final total = state.duration.inMilliseconds;
    final position = state.position.inMilliseconds.clamp(0, total).toDouble();
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.s,
      ),
      child: Row(
        children: [
          IconButton(
            key: const ValueKey('media-preview-video-play-pause'),
            tooltip: state.playing ? l10n.hermesPause : l10n.hermesPlay,
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            visualDensity: VisualDensity.standard,
            onPressed: state.ready
                ? () => unawaited(
                    state.playing ? _handle.pause() : _handle.play(),
                  )
                : null,
            icon: Icon(
              state.playing ? AppIcons.pause : AppIcons.playArrow,
              semanticLabel: state.playing ? l10n.hermesPause : l10n.hermesPlay,
              color: chroma.accentInk,
            ),
          ),
          Expanded(
            child: Semantics(
              slider: true,
              label: l10n.hermesPlay,
              value: formatMediaPreviewDuration(state.position),
              child: Slider(
                key: const ValueKey('media-preview-video-scrub'),
                min: 0,
                max: total <= 0 ? 1 : total.toDouble(),
                value: total <= 0 ? 0 : position,
                onChanged: total <= 0
                    ? null
                    : (value) => unawaited(
                        _handle.seek(Duration(milliseconds: value.round())),
                      ),
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Text(
            '${formatMediaPreviewDuration(state.position)} / '
            '${formatMediaPreviewDuration(state.duration)}',
            key: const ValueKey('media-preview-video-time'),
            style: Theme.of(
              context,
            ).textTheme.labelSmall?.copyWith(color: chroma.textSecondary),
          ),
        ],
      ),
    );
  }
}
