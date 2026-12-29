// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';
import '../../../core/config/spacing.dart';

/// Open Rail's compact switch with a clear toggled semantic state.
class OpenRailSwitch extends StatefulWidget {
  /// Creates a switch; a null callback disables it.
  const OpenRailSwitch({
    required this.value,
    required this.onChanged,
    this.semanticLabel,
    super.key,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final String? semanticLabel;

  @override
  State<OpenRailSwitch> createState() => _OpenRailSwitchState();
}

class _OpenRailSwitchState extends State<OpenRailSwitch> {
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final enabled = widget.onChanged != null;
    final duration = AppMotion.accessible(context, AppMotion.med);
    return Semantics(
      label: widget.semanticLabel,
      toggled: widget.value,
      enabled: enabled,
      button: true,
      child: FocusableActionDetector(
        enabled: enabled,
        mouseCursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(
            onInvoke: (_) {
              widget.onChanged?.call(!widget.value);
              return null;
            },
          ),
        },
        onShowFocusHighlight: (value) => setState(() => _focused = value),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => widget.onChanged!(!widget.value) : null,
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
          onTapCancel: enabled ? () => setState(() => _pressed = false) : null,
          child: SizedBox(
            width: AppLayout.hitTarget,
            height: AppLayout.hitTarget,
            child: Center(
              child: Opacity(
                opacity: enabled ? 1 : .5,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    if (_focused)
                      Positioned(
                        left: -4,
                        top: -4,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.pill),
                            border: Border.all(
                              color: chroma.accentBorder,
                              width: 2,
                            ),
                          ),
                          child: const SizedBox(width: 52, height: 34),
                        ),
                      ),
                    AnimatedContainer(
                      duration: AppMotion.accessible(context, AppMotion.fast),
                      width: 44,
                      height: 26,
                      decoration: BoxDecoration(
                        color: widget.value
                            ? chroma.accentContainer
                            : chroma.surfaceRaised,
                        borderRadius: BorderRadius.circular(AppRadius.pill),
                        border: Border.all(
                          color: widget.value
                              ? chroma.accentBorder
                              : chroma.borderSubtle,
                        ),
                      ),
                      child: Stack(
                        children: [
                          AnimatedPositionedDirectional(
                            duration: duration,
                            curve: AppMotion.easeSpring,
                            start: widget.value ? (_pressed ? 15 : 21) : 3,
                            top: 3,
                            child: AnimatedContainer(
                              duration: AppMotion.accessible(
                                context,
                                AppMotion.fast,
                              ),
                              curve: AppMotion.easeOut,
                              width: _pressed ? 24 : 18,
                              height: 18,
                              decoration: BoxDecoration(
                                color: widget.value
                                    ? chroma.accent
                                    : chroma.textTertiary,
                                borderRadius: BorderRadius.circular(
                                  AppRadius.pill,
                                ),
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
