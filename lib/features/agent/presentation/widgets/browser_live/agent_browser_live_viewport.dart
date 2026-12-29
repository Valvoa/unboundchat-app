// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/async/bounded.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/elevation.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../data/providers/agent_browser_controls_provider.dart';
import '../../../domain/agent_browser_live_state.dart';

/// Stable keys for the live browser viewport, used by widget tests.
abstract final class AgentBrowserLiveViewportKeys {
  /// The page surface (native view, frame, or placeholder).
  static const page = ValueKey('agent.browserLive.page');

  /// The veil that blocks input while the agent is browsing.
  static const agentDrivingOverlay = ValueKey(
    'agent.browserLive.agentDrivingOverlay',
  );

  /// The input layer that forwards taps, scrolls and keys to a frame page.
  static const frameInput = ValueKey('agent.browserLive.frameInput');
}

/// The page area of the live browser panel.
///
/// WebView platforms embed the running page; Linux shows bounded frames and
/// forwards taps, scrolls and keys while the user is in control. While the
/// agent drives, a light veil blocks input and points to Take control.
class AgentBrowserLiveViewport extends ConsumerStatefulWidget {
  const AgentBrowserLiveViewport({
    super.key,
    required this.live,
    required this.inControl,
  });

  /// The current browser state (session, thumbnail, takeover flag).
  final AgentBrowserLiveState live;

  /// Whether the user holds control; input reaches the page only then.
  final bool inControl;

  @override
  ConsumerState<AgentBrowserLiveViewport> createState() =>
      _AgentBrowserLiveViewportState();
}

class _AgentBrowserLiveViewportState
    extends ConsumerState<AgentBrowserLiveViewport> {
  final _focusNode = FocusNode(debugLabel: 'agentBrowserFrame');
  Widget? _nativeView;
  String? _nativeSessionId;
  // One dispatched operation plus a bounded backlog; preserve accepted order.
  static const _maxPendingInput = 32;
  final _pendingInput = <Future<void> Function()>[];
  bool _inputRunning = false;
  Offset _pendingScroll = Offset.zero;
  bool _scrollQueued = false;
  int _controlGeneration = 0;
  int _pasteSequence = 0;

  static final _namedKeys = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.enter: 'Enter',
    LogicalKeyboardKey.numpadEnter: 'Enter',
    LogicalKeyboardKey.backspace: 'Backspace',
    LogicalKeyboardKey.delete: 'Delete',
    LogicalKeyboardKey.tab: 'Tab',
    LogicalKeyboardKey.escape: 'Escape',
    LogicalKeyboardKey.arrowLeft: 'ArrowLeft',
    LogicalKeyboardKey.arrowRight: 'ArrowRight',
    LogicalKeyboardKey.arrowUp: 'ArrowUp',
    LogicalKeyboardKey.arrowDown: 'ArrowDown',
    LogicalKeyboardKey.home: 'Home',
    LogicalKeyboardKey.end: 'End',
    LogicalKeyboardKey.pageUp: 'PageUp',
    LogicalKeyboardKey.pageDown: 'PageDown',
  };

  @override
  void didUpdateWidget(covariant AgentBrowserLiveViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.inControl != widget.inControl ||
        oldWidget.live.sessionId != widget.live.sessionId) {
      _retireInput('control_changed');
    }
    if (oldWidget.inControl && !widget.inControl) _focusNode.unfocus();
  }

  @override
  void dispose() {
    _retireInput('disposed');
    _focusNode.dispose();
    super.dispose();
  }

  AgentBrowserControls get _controls => ref.read(agentBrowserControlsProvider);

  void _cancelInput(String reason, int count) {
    if (count == 0) return;
    AppLogger.instance.event(
      LogEvents.agentBrowserNativeCallCancelled,
      fields: {
        'operation': LogValue.token('live_input'),
        'reason': LogValue.token(reason),
        'recordCount': LogValue.count(count),
      },
    );
  }

  void _retireInput(String reason) {
    _controlGeneration++;
    _cancelInput(reason, _pendingInput.length);
    _pendingInput.clear();
    _pendingScroll = Offset.zero;
    _scrollQueued = false;
  }

  /// Keep accepted input ordered without retaining an unbounded Future chain.
  bool _enqueue(String sessionId, Future<void> Function() operation) {
    final generation = _controlGeneration;
    if (!mounted || !widget.inControl || widget.live.sessionId != sessionId) {
      return false;
    }
    if (_pendingInput.length >= _maxPendingInput) {
      _cancelInput('queue_full', 1);
      return false;
    }
    _pendingInput.add(() async {
      if (mounted &&
          widget.inControl &&
          widget.live.sessionId == sessionId &&
          _controlGeneration == generation) {
        await operation();
      }
    });
    if (!_inputRunning) unawaited(_drainInput());
    return true;
  }

  Future<void> _drainInput() async {
    _inputRunning = true;
    while (_pendingInput.isNotEmpty) {
      final operation = _pendingInput.removeAt(0);
      try {
        await operation();
      } catch (error, stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentBrowserLiveControlFailed,
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    _inputRunning = false;
  }

  Offset _toPage(Offset local, Size view) {
    final page = _controls.pageSize;
    return Offset(
      (local.dx / view.width * page.width).clamp(0, page.width),
      (local.dy / view.height * page.height).clamp(0, page.height),
    );
  }

  void _queueScroll(Offset viewDelta, Size view) {
    final scale = _controls.pageSize.width / view.width;
    _pendingScroll += viewDelta * scale;
    if (_scrollQueued) return;
    _scrollQueued = true;
    final sessionId = widget.live.sessionId;
    final accepted = _enqueue(sessionId, () async {
      final delta = _pendingScroll;
      _pendingScroll = Offset.zero;
      _scrollQueued = false;
      if (delta == Offset.zero) return;
      await _controls.scroll(sessionId, delta);
    });
    if (!accepted) {
      _pendingScroll = Offset.zero;
      _scrollQueued = false;
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!widget.inControl || event is KeyUpEvent) return KeyEventResult.ignored;
    final sessionId = widget.live.sessionId;
    final keyboard = HardwareKeyboard.instance;
    if ((keyboard.isControlPressed || keyboard.isMetaPressed) &&
        !keyboard.isAltPressed &&
        event.logicalKey == LogicalKeyboardKey.keyV) {
      final generation = _controlGeneration;
      _enqueue(sessionId, () => _paste(sessionId, generation));
      return KeyEventResult.handled;
    }
    final named = _namedKeys[event.logicalKey];
    final modified =
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isAltPressed;
    final label = event.logicalKey.keyLabel;
    final shortcut = modified && label.runes.length == 1
        ? label.toLowerCase()
        : null;
    final key = named ?? shortcut;
    if (key != null) {
      final chord = [
        if (keyboard.isControlPressed) 'Control',
        if (keyboard.isMetaPressed) 'Meta',
        if (keyboard.isAltPressed) 'Alt',
        if (keyboard.isShiftPressed) 'Shift',
        key,
      ].join('+');
      _enqueue(sessionId, () => _controls.pressKey(sessionId, chord));
      return KeyEventResult.handled;
    }
    final character = event.character;
    if (character == null ||
        character.isEmpty ||
        modified ||
        character.runes.any((rune) => rune < 0x20 || rune == 0x7f)) {
      return KeyEventResult.ignored;
    }
    _enqueue(sessionId, () => _controls.typeText(sessionId, character));
    return KeyEventResult.handled;
  }

  Future<void> _paste(String sessionId, int generation) async {
    var active = true;
    bool current() =>
        active &&
        mounted &&
        widget.inControl &&
        widget.live.sessionId == sessionId &&
        _controlGeneration == generation;
    if (!current()) return;
    final sequence = ++_pasteSequence;
    final stopwatch = Stopwatch()..start();
    // Native-call events own the clipboard read/insertion lifecycle. Neither
    // clipboard contents nor the destination page enter diagnostics.
    final fields = {
      'operation': LogValue.token('live_paste'),
      'operationId': LogValue.count(sequence),
    };
    AppLogger.instance.event(
      LogEvents.agentBrowserNativeCallStarted,
      fields: fields,
    );
    try {
      final completed = await boundedOr<bool?>(
        () async {
          final data = await Clipboard.getData(Clipboard.kTextPlain);
          final text = data?.text ?? '';
          // The Linux helper accepts at most 4000 UTF-16 units per insertion.
          // One queue entry keeps later input from splitting the paste.
          for (var start = 0; start < text.length;) {
            if (!current()) return false;
            var end = (start + 4000).clamp(0, text.length);
            if (end < text.length &&
                text.codeUnitAt(end - 1) >= 0xd800 &&
                text.codeUnitAt(end - 1) <= 0xdbff) {
              end--;
            }
            await _controls.typeText(sessionId, text.substring(start, end));
            start = end;
          }
          return current();
        }(),
        fallback: null,
        within: InteractionBudgets.longOperation,
        onFailure: LogEvents.agentBrowserLiveControlFailed,
        fields: fields,
      );
      // boundedOr owns failure/timeout logging; a late clipboard response
      // loses insertion authority when this operation's deadline expires.
      if (completed != null) {
        AppLogger.instance.event(
          completed
              ? LogEvents.agentBrowserNativeCallOk
              : LogEvents.agentBrowserNativeCallCancelled,
          fields: {...fields, 'elapsedMs': LogValue.elapsed(stopwatch.elapsed)},
        );
      }
    } finally {
      active = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final controls = ref.watch(agentBrowserControlsProvider);
    final sessionId = widget.live.sessionId;
    final surface = controls.surfaceFor(sessionId);
    if (surface == AgentBrowserLiveSurface.nativeView &&
        _nativeSessionId != sessionId) {
      _nativeSessionId = sessionId;
      _nativeView = controls.buildLiveView(sessionId);
    }
    final native = surface == AgentBrowserLiveSurface.nativeView
        ? _nativeView
        : null;
    final thumbnail = widget.live.thumbnail;
    final Widget page;
    if (native != null) {
      page = native;
    } else if (thumbnail != null && thumbnail.isNotEmpty) {
      page = Image.memory(
        thumbnail,
        key: const ValueKey('agent.browserLive.frame'),
        fit: BoxFit.fill,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
      );
    } else {
      page = _WaitingForPage(label: l10n.agentBrowserLiveWaitingForView);
    }

    final forwardsInput =
        native == null &&
        surface == AgentBrowserLiveSurface.frameStream &&
        widget.inControl;
    final chroma = context.chroma;
    return Center(
      child: AspectRatio(
        aspectRatio: controls.pageSize.aspectRatio,
        child: Semantics(
          container: true,
          label: l10n.agentBrowserLiveViewSemantic,
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: AppRadius.rM,
              border: Border.all(
                color: widget.inControl ? chroma.accent : chroma.borderStrong,
                width: widget.inControl ? 2 : 1,
              ),
            ),
            child: ClipRRect(
              borderRadius: AppRadius.rM,
              child: ColoredBox(
                color: chroma.surfaceRaised,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    KeyedSubtree(
                      key: AgentBrowserLiveViewportKeys.page,
                      child: forwardsInput
                          ? _frameInput(page)
                          : IgnorePointer(
                              ignoring: native == null,
                              child: page,
                            ),
                    ),
                    if (!widget.inControl)
                      _AgentDrivingOverlay(
                        key: AgentBrowserLiveViewportKeys.agentDrivingOverlay,
                        label: l10n.agentBrowserLiveAgentDriving,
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

  Widget _frameInput(Widget page) {
    final sessionId = widget.live.sessionId;
    return LayoutBuilder(
      builder: (context, constraints) {
        final view = constraints.biggest;
        return Focus(
          key: AgentBrowserLiveViewportKeys.frameInput,
          focusNode: _focusNode,
          autofocus: true,
          onKeyEvent: _onKey,
          child: Listener(
            onPointerSignal: (event) {
              if (event is PointerScrollEvent) {
                _queueScroll(event.scrollDelta, view);
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: (details) {
                _focusNode.requestFocus();
                final point = _toPage(details.localPosition, view);
                _enqueue(sessionId, () => _controls.tap(sessionId, point));
              },
              onPanUpdate: (details) => _queueScroll(-details.delta, view),
              child: MouseRegion(cursor: SystemMouseCursors.click, child: page),
            ),
          ),
        );
      },
    );
  }
}

class _AgentDrivingOverlay extends StatelessWidget {
  const _AgentDrivingOverlay({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      container: true,
      liveRegion: true,
      label: label,
      excludeSemantics: true,
      child: AbsorbPointer(
        child: ColoredBox(
          color: chroma.canvas.withValues(alpha: 0.16),
          child: Align(
            alignment: Alignment.bottomCenter,
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.m),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: chroma.surface,
                  borderRadius: AppRadius.rPill,
                  border: Border.all(color: chroma.borderSubtle),
                  boxShadow: AppElevation.floatingShadow(chroma),
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.m + AppSpacing.xs,
                    vertical: AppSpacing.s + 2,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        AppIcons.visibility,
                        size: 15,
                        color: chroma.textTertiary,
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Flexible(
                        child: Text(
                          label,
                          textAlign: TextAlign.center,
                          style: AppTypography.controlValue.copyWith(
                            color: chroma.textSecondary,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WaitingForPage extends StatelessWidget {
  const _WaitingForPage({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.language, size: 22, color: chroma.textDisabled),
            const SizedBox(height: AppSpacing.s),
            Text(
              label,
              textAlign: TextAlign.center,
              style: AppTypography.supporting.copyWith(
                color: chroma.textTertiary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
