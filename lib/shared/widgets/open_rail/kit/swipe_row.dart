// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Action exposed by a logical-direction swipe or accessibility action.
class SwipeAction {
  const SwipeAction({
    required this.icon,
    this.armedIcon,
    required this.label,
    required this.tone,
    required this.toneContainer,
    required this.onTriggered,
  });

  final IconData icon;
  final IconData? armedIcon;
  final String label;
  final Color tone;
  final Color toneContainer;
  final FutureOr<void> Function() onTriggered;
}

/// Horizontal swipe with a spring return. The row itself is never dismissed.
/// [startAction] fires when swiped toward the logical start edge (delete).
class SwipeRow extends StatefulWidget {
  const SwipeRow({
    required this.child,
    this.endAction,
    this.startAction,
    super.key,
  });

  final Widget child;
  final SwipeAction? endAction;
  final SwipeAction? startAction;

  @override
  State<SwipeRow> createState() => _SwipeRowState();
}

class _SwipeRowState extends State<SwipeRow>
    with SingleTickerProviderStateMixin {
  late final AnimationController _return;
  @override
  void initState() {
    super.initState();
    _return = AnimationController(vsync: this, duration: AppMotion.slow)
      ..addListener(
        () => setState(
          () => _offset =
              _returnFrom * (1 - AppMotion.easeSpring.transform(_return.value)),
        ),
      );
  }

  double _offset = 0;
  double _returnFrom = 0;
  bool _armed = false;

  double get _logicalOffset =>
      _offset * (Directionality.of(context) == TextDirection.rtl ? -1 : 1);

  void _update(DragUpdateDetails details) {
    _return.stop();
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final delta = details.delta.dx * (rtl ? -1 : 1);
    var next = (_logicalOffset + delta).clamp(
      -AppLayout.swipeClamp,
      AppLayout.swipeClamp,
    );
    if (next > 0 && widget.endAction == null ||
        next < 0 && widget.startAction == null) {
      next = 0;
    }
    final armed = next.abs() >= AppLayout.swipeArm;
    if (armed && !_armed) {
      HapticFeedback.selectionClick();
    }
    setState(() {
      _offset = next * (rtl ? -1 : 1);
      _armed = armed;
    });
  }

  void _reportAction(SwipeAction action) {
    Future.sync(action.onTriggered).catchError((
      Object error,
      StackTrace stack,
    ) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'open_rail',
          context: ErrorDescription('while running a swipe action'),
        ),
      );
    });
  }

  void _end() {
    if (_offset == 0) return;
    final action = _logicalOffset > 0 ? widget.endAction : widget.startAction;
    if (_armed && action != null) _reportAction(action);
    _reset();
  }

  void _cancel() {
    if (_offset == 0) return;
    _reset();
  }

  void _reset() {
    _returnFrom = _offset;
    _armed = false;
    if (AppMotion.reduce(context)) {
      setState(() => _offset = 0);
    } else {
      _return.forward(from: 0);
    }
  }

  @override
  void dispose() {
    _return.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final logical = _logicalOffset;
    final action = logical > 0 ? widget.endAction : widget.startAction;
    final actions = <CustomSemanticsAction, VoidCallback>{};
    if (widget.startAction case final start?) {
      actions[CustomSemanticsAction(label: start.label)] = () =>
          _reportAction(start);
    }
    if (widget.endAction case final end?) {
      actions[CustomSemanticsAction(label: end.label)] = () =>
          _reportAction(end);
    }
    return Semantics(
      customSemanticsActions: actions,
      child: RawGestureDetector(
        behavior: HitTestBehavior.translucent,
        gestures: {
          _SwipeDragGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<_SwipeDragGestureRecognizer>(
                () => _SwipeDragGestureRecognizer(
                  supportedDevices: {
                    PointerDeviceKind.touch,
                    PointerDeviceKind.stylus,
                  },
                ),
                (recognizer) {
                  recognizer.onUpdate = _update;
                  recognizer.onEnd = (_) =>
                      recognizer.cancelled ? _cancel() : _end();
                  recognizer.onCancel = _cancel;
                },
              ),
        },
        child: Stack(
          children: [
            if (action != null && logical != 0)
              Positioned.fill(child: ColoredBox(color: action.toneContainer)),
            if (action != null && logical != 0)
              PositionedDirectional(
                start: logical > 0 ? 0 : null,
                end: logical < 0 ? 0 : null,
                top: 0,
                bottom: 0,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    minWidth: AppLayout.hitTarget,
                  ),
                  child: Padding(
                    padding: const EdgeInsetsDirectional.symmetric(
                      horizontal: 24,
                    ),
                    child: AnimatedScale(
                      scale: _armed ? 1.12 : 1,
                      duration: AppMotion.accessible(context, AppMotion.med),
                      curve: AppMotion.easeSpring,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _armed
                                ? action.armedIcon ?? action.icon
                                : action.icon,
                            color: action.tone,
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            action.label,
                            style: AppTypography.compactLabel.copyWith(
                              color: action.tone,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            Transform.translate(
              offset: Offset(_offset, 0),
              child: widget.child,
            ),
          ],
        ),
      ),
    );
  }
}

// Flutter sends onEnd for an accepted drag even when its pointer was cancelled.
class _SwipeDragGestureRecognizer extends HorizontalDragGestureRecognizer {
  _SwipeDragGestureRecognizer({required super.supportedDevices});

  bool cancelled = false;

  @override
  void handleEvent(PointerEvent event) {
    if (event is PointerCancelEvent) cancelled = true;
    super.handleEvent(event);
    if (event is PointerCancelEvent) cancelled = false;
  }
}
