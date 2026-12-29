// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../hermes/hermes_media.dart';
import 'audio_message_player.dart';
import 'audio_message_placeholder.dart';

/// A plaintext source remains leased until the player confirms native release.
class HermesMediaPlayback extends StatefulWidget {
  const HermesMediaPlayback({
    super.key,
    required this.asset,
    required this.vault,
    this.unplayed = false,
    this.sending = false,
    this.onFirstPlay,
  });
  final HermesStoredMedia asset;
  final HermesMediaVaultPort vault;

  /// The outbound recording is being sent; playback waits for delivery.
  final bool sending;

  /// Whether this recording still deserves the "not played yet" marker.
  ///
  /// The stored answer; the marker also disappears the moment playback starts
  /// here, without waiting for the write to come back through the stream.
  final bool unplayed;

  /// Fired once, when this asset is played for the first time in this
  /// widget's life, carrying the asset that was played.
  ///
  /// A replay is deliberately silent, so the listener inherits a signal rather
  /// than a stream of events to de-duplicate. The identity travels with it
  /// because one message can resolve to more than one candidate asset.
  final ValueChanged<HermesMediaAssetVersion>? onFirstPlay;
  @override
  State<HermesMediaPlayback> createState() => _HermesMediaPlaybackState();
}

class _HermesMediaPlaybackState extends State<HermesMediaPlayback> {
  String? _path;
  bool _busy = false;
  bool _failed = false;
  bool _playerBuilt = false;
  bool _everPlayed = false;
  Completer<void>? _released;

  void _release() {
    final released = _released;
    if (released != null && !released.isCompleted) released.complete();
  }

  void _stop() {
    if (!_playerBuilt) _release();
    if (mounted) setState(() => _path = null);
  }

  Future<void> _play() async {
    if (_busy || widget.sending) return;
    if (!_everPlayed) {
      _everPlayed = true;
      widget.onFirstPlay?.call(widget.asset.version);
    }
    setState(() {
      _busy = true;
      _failed = false;
    });
    _released = Completer<void>();
    final vault = widget.vault;
    try {
      await vault.withTemporaryFile<void>(
        version: widget.asset.version,
        extension: 'audio',
        onCancel: _stop,
        action: (path) async {
          if (!mounted || _released!.isCompleted) return;
          setState(() => _path = path);
          await _released!.future;
        },
      );
      // log-hygiene: ignore _failed renders the localized audioPlaybackError below
    } catch (error) {
      if (mounted && identical(widget.vault, vault)) {
        setState(() => _failed = true);
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _path = null;
        });
      }
      _playerBuilt = false;
    }
  }

  @override
  void didUpdateWidget(covariant HermesMediaPlayback oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.vault, widget.vault) ||
        oldWidget.asset.version != widget.asset.version) {
      _stop();
    }
  }

  @override
  void dispose() {
    if (!_playerBuilt) _release();
    // A mounted child confirms release after its actual native dispose.
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final Widget player;
    if (_path != null && !widget.sending) {
      final path = _path!;
      _playerBuilt = true;
      // No second stop control: the player's own play/pause already is one,
      // and a voice message should read as a player, not as a player plus a
      // row of words.
      player = AudioMessagePlayer(
        key: ValueKey(path),
        filePath: path,
        autoPlay: true,
        onSourceReleased: _release,
      );
    } else {
      player = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AudioMessagePlaceholder(
            sending: widget.sending,
            contentColor: context.chroma.textSecondary,
            playButton: AudioPlayButtonSemantics(
              playing: false,
              onPressed: _busy ? null : _play,
              child: IconButton(
                tooltip: l10n.hermesPlay,
                constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
                visualDensity: VisualDensity.standard,
                onPressed: _busy ? null : _play,
                icon: Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: context.chroma.textSecondary.withValues(alpha: 0.1),
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    AppIcons.playArrow,
                    size: 22,
                    color: context.chroma.textSecondary,
                  ),
                ),
              ),
            ),
          ),
          if (_failed) Text(l10n.audioPlaybackError),
        ],
      );
    }
    // Optimistic: the stamp is written asynchronously, but the reader tapped
    // Play and must not see the marker survive their own tap for a frame.
    final showUnplayed = widget.unplayed && !_everPlayed;
    return Container(
      margin: const EdgeInsets.only(bottom: 2),
      decoration: BoxDecoration(
        color: widget.asset.direction == HermesMessageDirection.outbound
            ? context.chroma.accentContainer
            : context.chroma.surfaceRaised,
        borderRadius: BorderRadius.circular(12),
      ),
      child: showUnplayed
          ? Row(
              mainAxisSize: MainAxisSize.min,
              // The dot sits level with the duration at the trailing edge of
              // the track, where every messenger puts it, and mirrors itself
              // in RTL because the row follows the reading direction.
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Flexible(child: player),
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    end: AppSpacing.s,
                    bottom: 10,
                  ),
                  child: _unplayedMarker(context, l10n),
                ),
              ],
            )
          : player,
    );
  }

  /// Not a control: it carries meaning for a screen reader and nothing else,
  /// so it stays well under a touch target and takes no gesture.
  Widget _unplayedMarker(BuildContext context, AppLocalizations l10n) =>
      Semantics(
        // Its own node: the state belongs to the recording, not to the play
        // button it sits next to, and merging it there would rename that
        // button in every screen reader.
        container: true,
        label: l10n.hermesMediaNotPlayed,
        child: Container(
          key: ValueKey(
            'hermes-media-unplayed-${widget.asset.version.assetId}',
          ),
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            color: context.chroma.accent,
            shape: BoxShape.circle,
          ),
        ),
      );
}
