// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import '../../../../core/errors/exceptions.dart';
import 'audio_message_placeholder.dart';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../data/providers/audio_backend_providers.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// A compact audio player widget for voice messages in chat bubbles.
///
/// Uses `audioplayers` package for cross-platform playback with:
/// - Play/pause button
/// - Progress bar with seek functionality
/// - Duration display
class AudioMessagePlayer extends StatelessWidget {
  final String filePath;
  final bool isUserMessage;
  final bool autoPlay;

  /// Called only after all native work and player disposal actually settle.
  final VoidCallback? onSourceReleased;

  const AudioMessagePlayer({
    super.key,
    required this.filePath,
    this.isUserMessage = false,
    this.autoPlay = false,
    this.onSourceReleased,
  });

  @override
  Widget build(BuildContext context) =>
      _AudioMessagePlayerSource(key: ValueKey(filePath), source: this);
}

// Each source owns a separate state lifetime: mounted fences late callbacks,
// while disposal retains the old source until its native work actually settles.
class _AudioMessagePlayerSource extends ConsumerStatefulWidget {
  const _AudioMessagePlayerSource({super.key, required this.source});

  final AudioMessagePlayer source;

  String get filePath => source.filePath;
  bool get autoPlay => source.autoPlay;
  VoidCallback? get onSourceReleased => source.onSourceReleased;

  @override
  ConsumerState<_AudioMessagePlayerSource> createState() =>
      _AudioMessagePlayerState();
}

class _AudioMessagePlayerState
    extends ConsumerState<_AudioMessagePlayerSource> {
  AudioPlayer? _player;
  final Set<Future<void>> _nativeWork = {};
  Future<void>? _sourceRelease;

  Future<T> _native<T>(Future<T> operation) {
    late Future<void> settled;
    settled = operation
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              LogEvents.uiSectionUnavailable,
              fields: {
                'entityKind': LogValue.token('audio_message_player'),
                'errorRuntimeType': LogValue.errorType(error),
                'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
              },
              error: error,
            );

            // The caller reports native failures, including its visible timeout.
          },
        )
        .whenComplete(() => _nativeWork.remove(settled));
    _nativeWork.add(settled);
    return operation;
  }

  bool _isLoading = false; // Start false - only load when tapped
  bool _hasError = false;
  bool _isPlaying = false;
  bool _isInitialized = false; // Track if player has been initialized
  bool _isHovered = false; // Hover state for play button
  Duration _duration = Duration.zero;
  Duration _position = Duration.zero;

  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<Duration>? _durationSubscription;
  StreamSubscription<PlayerState>? _stateSubscription;

  @override
  void initState() {
    super.initState();
    // Auto-play: initialize and start immediately (for TTS audio)
    // Otherwise lazy: don't create AudioPlayer until user taps play
    if (widget.autoPlay) {
      _isLoading = true;
      runDetachedAction(
        event: LogEvents.chatAudioAutoplayFailed,
        within: InteractionBudgets.longOperation,
        action: () async {
          await _initPlayer();
          if (_isInitialized && _player != null && mounted) {
            try {
              await _native(
                _player!.resume(),
              ).timeout(InteractionBudgets.provider);
            } catch (error) {
              if (mounted) {
                setState(() {
                  _hasError = true;
                  _isLoading = false;
                });
              }
              rethrow;
            }
          }
        },
      );
    }
  }

  Future<void> _initPlayer() async {
    final stopwatch = Stopwatch()..start();
    Duration remainingStorageBudget() {
      final elapsed = stopwatch.elapsed;
      return elapsed < InteractionBudgets.storage
          ? InteractionBudgets.storage - elapsed
          : Duration.zero;
    }

    try {
      // Check if file exists first
      final file = File(widget.filePath);
      final exists = await file.exists().timeout(remainingStorageBudget());
      AppLogger.instance.event(
        LogEvents.chatAudioPlaybackTrace,
        fields: {
          'phase': LogValue.token('file_check'),
          'fileExists': LogValue.flag(exists),
        },
      );

      if (!mounted) return;

      if (!exists) {
        AppLogger.instance.event(
          LogEvents.chatAudioPlaybackTrace,
          fields: {'phase': LogValue.token('file_missing')},
        );
        setState(() {
          _hasError = true;
          _isLoading = false;
        });
        return;
      }

      final fileSize = await file.length().timeout(remainingStorageBudget());
      AppLogger.instance.event(
        LogEvents.chatAudioPlaybackTrace,
        fields: {
          'phase': LogValue.token('file_ready'),
          'fileBytes': LogValue.count(fileSize),
        },
      );

      if (!mounted) return;

      // On Linux a player that cannot build playbin aborts the app natively,
      // so ask first. On "no" build none; the gate owns the one diagnostic.
      final backendGate = ref.read(audioBackendGateProvider);
      if (!await backendGate.isAvailable()) {
        if (mounted) {
          setState(() {
            _hasError = true;
            _isLoading = false;
          });
        }
        return;
      }

      if (!mounted) return;

      // Create player instance
      AppLogger.instance.event(
        LogEvents.chatAudioPlaybackTrace,
        fields: {'phase': LogValue.token('player_create')},
      );
      _player = AudioPlayer();

      // Set up event listeners before loading
      _positionSubscription = _player!.onPositionChanged.listen((position) {
        if (mounted) {
          setState(() => _position = position);
        }
      });

      _durationSubscription = _player!.onDurationChanged.listen((duration) {
        if (mounted) {
          setState(() => _duration = duration);
        }
      });

      _stateSubscription = _player!.onPlayerStateChanged.listen((state) {
        if (mounted) {
          setState(() => _isPlaying = state == PlayerState.playing);
          // Reset position when playback completes
          if (state == PlayerState.completed) {
            setState(() => _position = Duration.zero);
          }
        }
      });

      // Load the audio file
      AppLogger.instance.event(
        LogEvents.chatAudioPlaybackTrace,
        fields: {'phase': LogValue.token('source_load')},
      );
      await _native(
        _player!.setSourceDeviceFile(widget.filePath),
      ).timeout(remainingStorageBudget());

      if (!mounted) {
        _disposePlayer();
        return;
      }

      // Get duration (may be available after setSource)
      final duration = await _native(
        _player!.getDuration(),
      ).timeout(remainingStorageBudget());
      AppLogger.instance.event(
        LogEvents.chatAudioPlaybackTrace,
        fields: {
          'phase': LogValue.token('duration_read'),
          if (duration != null) 'elapsedMs': LogValue.elapsed(duration),
        },
      );

      if (!mounted) {
        _disposePlayer();
        return;
      }

      setState(() {
        if (duration != null) {
          _duration = duration;
        }
        _isLoading = false;
        _isInitialized = true;
      });

      AppLogger.instance.event(
        LogEvents.chatAudioPlaybackTrace,
        fields: {'phase': LogValue.token('initialization_complete')},
      );
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        e is TimeoutException
            ? LogEvents.chatAudioPlaybackTimedOut
            : LogEvents.chatAudioPlaybackFailed,
        fields: {
          'phase': LogValue.token('initialization'),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: widget.onSourceReleased == null ? e : null,
        stackTrace: stackTrace,
        localErrorDetail: widget.onSourceReleased == null,
      );
      if (mounted) {
        setState(() {
          _hasError = true;
          _isLoading = false;
        });
      }
    }
  }

  void _disposePlayer() {
    _sourceRelease ??= _releaseSource();
    runDetachedAction(
      event: LogEvents.chatAudioPlaybackFailed,
      within: InteractionBudgets.storage,
      action: () => _sourceRelease!,
    );
  }

  Future<void> _releaseSource() async {
    final player = _player;
    _player = null;
    await Future.wait([
      if (_positionSubscription != null) _positionSubscription!.cancel(),
      if (_durationSubscription != null) _durationSubscription!.cancel(),
      if (_stateSubscription != null) _stateSubscription!.cancel(),
      ..._nativeWork,
    ]);
    await player?.dispose();
    widget.onSourceReleased?.call();
  }

  @override
  void dispose() {
    _disposePlayer();
    super.dispose();
  }

  Future<void> _togglePlayPause() async {
    // Lazy initialization: create player on first tap
    if (!_isInitialized) {
      setState(() => _isLoading = true);
      await _initPlayer();
      if (_hasError || !_isInitialized) return;
      // Start playing immediately after initialization
      try {
        await _native(_player!.resume()).timeout(InteractionBudgets.provider);
      } catch (e, stackTrace) {
        AppLogger.instance.event(
          e is TimeoutException
              ? LogEvents.chatAudioPlaybackTimedOut
              : LogEvents.chatAudioPlaybackFailed,
          fields: {
            'phase': LogValue.token('start'),
            'errorRuntimeType': LogValue.errorType(e),
          },
          error: widget.onSourceReleased == null ? e : null,
          stackTrace: stackTrace,
          localErrorDetail: widget.onSourceReleased == null,
        );
        if (mounted) {
          AppFeedback.error(
            context,
            AppLocalizations.of(context)!.audioPlaybackError,
          );
        }
      }
      return;
    }

    if (_player == null) return;

    try {
      if (_isPlaying) {
        await _native(_player!.pause()).timeout(InteractionBudgets.provider);
      } else {
        // If playback completed, restart from beginning using play()
        // (seek + resume is unreliable on Windows after completion)
        final state = _player!.state;
        if (state == PlayerState.completed) {
          await _native(
            _player!.play(DeviceFileSource(widget.filePath)),
          ).timeout(InteractionBudgets.provider);
        } else {
          await _native(_player!.resume()).timeout(InteractionBudgets.provider);
        }
      }
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        e is TimeoutException
            ? LogEvents.chatAudioPlaybackTimedOut
            : LogEvents.chatAudioPlaybackFailed,
        fields: {
          'phase': LogValue.token('toggle'),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: widget.onSourceReleased == null ? e : null,
        stackTrace: stackTrace,
        localErrorDetail: widget.onSourceReleased == null,
      );
      if (mounted) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.audioPlaybackError,
        );
      }
    }
  }

  Future<void> _seek(double value) async {
    if (_player == null || _duration.inMilliseconds == 0) return;

    try {
      final position = Duration(
        milliseconds: (value * _duration.inMilliseconds).round(),
      );
      await _native(
        _player!.seek(position),
      ).timeout(InteractionBudgets.provider);
    } catch (e, stackTrace) {
      AppLogger.instance.event(
        e is TimeoutException
            ? LogEvents.chatAudioPlaybackTimedOut
            : LogEvents.chatAudioPlaybackFailed,
        fields: {
          'phase': LogValue.token('seek'),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: widget.onSourceReleased == null ? e : null,
        stackTrace: stackTrace,
        localErrorDetail: widget.onSourceReleased == null,
      );
      if (mounted) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.audioPlaybackError,
        );
      }
    }
  }

  String _formatDuration(Duration duration) {
    final mins = duration.inMinutes;
    final secs = duration.inSeconds % 60;
    return '$mins:${secs.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    // Player sits inside the user's accent bubble or the assistant's
    // bordered card; secondary ink reads cleanly on both surfaces.
    final contentColor = context.chroma.textSecondary;
    final sliderInactiveColor = contentColor.withValues(alpha: 0.3);

    if (_hasError) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: context.chroma.danger.withValues(alpha: 0.14),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: context.chroma.danger.withValues(alpha: 0.45),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.errorOutline, size: 18, color: context.chroma.danger),
            const SizedBox(width: 8),
            Text(
              l10n.audioPlaybackError,
              style: TextStyle(color: context.chroma.danger, fontSize: 13),
            ),
          ],
        ),
      );
    }

    if (_isLoading) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: contentColor,
              ),
            ),
            const SizedBox(width: 8),
            Text(
              l10n.loading,
              style: TextStyle(color: contentColor, fontSize: 13),
            ),
          ],
        ),
      );
    }

    // Show "ready to play" state when not yet initialized (lazy loading)
    // This is a lightweight placeholder until user taps play
    if (!_isInitialized) {
      return AudioMessagePlaceholder(
        contentColor: contentColor,
        playButton: _buildPlayButton(
          icon: AppIcons.playArrow,
          contentColor: contentColor,
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      constraints: const BoxConstraints(maxWidth: 240),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Play/Pause button with hover effect
          _buildPlayButton(
            icon: _isPlaying ? AppIcons.pause : AppIcons.playArrow,
            contentColor: contentColor,
          ),
          const SizedBox(width: 8),
          // Progress bar and duration
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Slider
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
                  ),
                  child: Slider(
                    value: _duration.inMilliseconds > 0
                        ? (_position.inMilliseconds / _duration.inMilliseconds)
                              .clamp(0.0, 1.0)
                        : 0.0,
                    onChanged: _seek,
                    semanticFormatterCallback: audioPositionSemantics(
                      _duration,
                    ),
                  ),
                ),
                // Duration text
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _formatDuration(_position),
                        style: TextStyle(
                          color: contentColor,
                          fontSize: 11,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      Text(
                        _formatDuration(_duration),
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
        ],
      ),
    );
  }

  /// Builds the play/pause button with hover effect
  Widget _buildPlayButton({
    required IconData icon,
    required Color contentColor,
  }) => AudioPlayButtonSemantics(
    playing: _isPlaying,
    onPressed: _togglePlayPause,
    child: _buildPlayButtonVisual(icon: icon, contentColor: contentColor),
  );

  Widget _buildPlayButtonVisual({
    required IconData icon,
    required Color contentColor,
  }) {
    if (widget.onSourceReleased != null) {
      final l10n = AppLocalizations.of(context)!;
      return IconButton(
        tooltip: _isPlaying ? l10n.hermesPause : l10n.hermesPlay,
        constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
        onPressed: _togglePlayPause,
        icon: Icon(icon, color: contentColor),
      );
    }
    return MouseRegion(
      onEnter: (_) => setState(() => _isHovered = true),
      onExit: (_) => setState(() => _isHovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: _togglePlayPause,
        child: AnimatedContainer(
          duration: AppMotion.accessible(context, AppMotion.fast),
          curve: AppMotion.easeOut,
          width: 36,
          height: 36,
          decoration: BoxDecoration(
            color: _isHovered
                ? contentColor.withValues(alpha: 0.2)
                : contentColor.withValues(alpha: 0.1),
            shape: BoxShape.circle,
            boxShadow: _isHovered
                ? [
                    BoxShadow(
                      color: contentColor.withValues(alpha: 0.15),
                      blurRadius: 8,
                      spreadRadius: 1,
                    ),
                  ]
                : null,
          ),
          child: AnimatedScale(
            scale: _isHovered ? 1.1 : 1.0,
            duration: AppMotion.accessible(context, AppMotion.fast),
            curve: AppMotion.easeOut,
            // Play-arrow glyphs are visually weighted toward the leading
            // edge — a 2px translation puts the optical center on the
            // circle's geometric center. Pause is symmetric, no nudge.
            child: Transform.translate(
              offset: icon == AppIcons.playArrow
                  ? const Offset(2, 0)
                  : Offset.zero,
              child: Icon(icon, color: contentColor, size: 22),
            ),
          ),
        ),
      ),
    );
  }
}
