// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/open_rail/kit/shake.dart';

/// The visible PIN cells and keypad. The PIN itself stays with the caller.
class PinPad extends StatefulWidget {
  const PinPad({
    required this.length,
    required this.entered,
    required this.onDigit,
    required this.onBackspace,
    required this.backspaceLabel,
    this.onBiometric,
    this.biometricLabel,
    this.wrong = false,
    this.enabled = true,
    this.dotsKey,
    this.onSubmit,
    this.progressLabel,
    super.key,
  });

  final int length;
  final int entered;
  final ValueChanged<String> onDigit;
  final VoidCallback onBackspace;
  final String backspaceLabel;
  final VoidCallback? onBiometric;
  final String? biometricLabel;
  final bool wrong;
  final bool enabled;
  final Key? dotsKey;
  final VoidCallback? onSubmit;
  final String? progressLabel;

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  static final _digitPattern = RegExp(r'^[0-9]$');
  final _shake = ShakeController();
  final _focusNode = FocusNode();
  FocusNode? _excludedAncestor;
  bool _hadKeyboardFocus = false;

  void _restoreFocus() {
    if (!widget.enabled ||
        !_hadKeyboardFocus ||
        _excludedAncestor?.descendantsAreFocusable == false) {
      return;
    }
    if (_focusNode.canRequestFocus && !_focusNode.hasFocus) {
      _focusNode.requestFocus();
    }
    _excludedAncestor?.removeListener(_restoreFocus);
    _excludedAncestor = null;
  }

  void _onFocusChange(bool focused) {
    if (focused) {
      _hadKeyboardFocus = true;
      return;
    }
    if (!_hadKeyboardFocus) return;
    for (final ancestor in _focusNode.ancestors) {
      if (!ancestor.descendantsAreFocusable) {
        _excludedAncestor?.removeListener(_restoreFocus);
        _excludedAncestor = ancestor..addListener(_restoreFocus);
        return;
      }
    }
  }

  VoidCallback? _focusThen(VoidCallback? action) {
    if (action == null) return null;
    return () {
      _focusNode.requestFocus();
      action();
    };
  }

  @override
  void didUpdateWidget(PinPad oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.wrong && !oldWidget.wrong) _shake.shake();
    if (widget.enabled && !oldWidget.enabled) _restoreFocus();
  }

  @override
  void dispose() {
    _excludedAncestor?.removeListener(_restoreFocus);
    _focusNode.dispose();
    _shake.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (!widget.enabled || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      widget.onBackspace();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter) {
      if (widget.onSubmit != null) {
        widget.onSubmit!();
        return KeyEventResult.handled;
      }
    }
    final label = event.character;
    if (label != null && _digitPattern.hasMatch(label)) {
      widget.onDigit(label);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onFocusChange: _onFocusChange,
      onKeyEvent: _onKey,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ShakeTransition(
            controller: _shake,
            child: Semantics(
              label: widget.progressLabel,
              excludeSemantics: true,
              child: Row(
                key: widget.dotsKey,
                textDirection: TextDirection.ltr,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var index = 0; index < widget.length; index++) ...[
                    if (index > 0) const SizedBox(width: 14),
                    AnimatedRotation(
                      turns: index < widget.entered && !widget.wrong ? .125 : 0,
                      duration: AppMotion.accessible(context, AppMotion.med),
                      curve: AppMotion.easeSpring,
                      child: AnimatedScale(
                        scale: index < widget.entered && !widget.wrong
                            ? 1.15
                            : 1,
                        duration: AppMotion.accessible(context, AppMotion.med),
                        curve: AppMotion.easeSpring,
                        child: AnimatedContainer(
                          duration: AppMotion.accessible(
                            context,
                            AppMotion.med,
                          ),
                          width: 14,
                          height: 14,
                          decoration: BoxDecoration(
                            color: widget.wrong
                                ? c.danger
                                : index < widget.entered
                                ? c.accent
                                : Colors.transparent,
                            borderRadius: AppRadius.rXS,
                            border: widget.wrong || index < widget.entered
                                ? null
                                : Border.all(color: c.borderStrong, width: 1.5),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 40),
          for (final row in const [
            ['1', '2', '3'],
            ['4', '5', '6'],
            ['7', '8', '9'],
          ]) ...[_keyRow(context, row), const SizedBox(height: 14)],
          _keyRow(context, const ['', '0', 'delete']),
        ],
      ),
    );
  }

  Widget _keyRow(BuildContext context, List<String> row) {
    final width = MediaQuery.sizeOf(context).width;
    final size = ((width - 80) / 3).clamp(56.0, 72.0);
    return Row(
      mainAxisSize: MainAxisSize.min,
      textDirection: TextDirection.ltr,
      children: [
        for (var index = 0; index < row.length; index++) ...[
          if (index > 0) const SizedBox(width: 14),
          if (row[index] == 'delete')
            _PinIconKey(
              size: size,
              icon: AppIcons.backspaceOutlined,
              label: widget.backspaceLabel,
              onPressed: widget.enabled ? _focusThen(widget.onBackspace) : null,
              mirror: true,
            )
          else if (row[index].isEmpty)
            widget.onBiometric == null
                ? SizedBox.square(dimension: size)
                : _PinIconKey(
                    size: size,
                    icon: AppIcons.fingerprint,
                    label: widget.biometricLabel ?? '',
                    onPressed: widget.enabled
                        ? _focusThen(widget.onBiometric)
                        : null,
                  )
          else
            _PinDigitKey(
              size: size,
              digit: row[index],
              onPressed: widget.enabled
                  ? _focusThen(() => widget.onDigit(row[index]))
                  : null,
            ),
        ],
      ],
    );
  }
}

class _PinDigitKey extends StatefulWidget {
  const _PinDigitKey({
    required this.size,
    required this.digit,
    required this.onPressed,
  });

  final double size;
  final String digit;
  final VoidCallback? onPressed;

  static const _letters = {
    '2': 'ABC',
    '3': 'DEF',
    '4': 'GHI',
    '5': 'JKL',
    '6': 'MNO',
    '7': 'PQRS',
    '8': 'TUV',
    '9': 'WXYZ',
  };

  @override
  State<_PinDigitKey> createState() => _PinDigitKeyState();
}

class _PinDigitKeyState extends State<_PinDigitKey> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      button: true,
      enabled: widget.onPressed != null,
      label: widget.digit,
      excludeSemantics: true,
      onTap: widget.onPressed,
      child: AnimatedScale(
        scale: _pressed ? AppPressScale.pinKey : 1,
        duration: AppMotion.accessible(context, AppMotion.fast),
        child: SizedBox.square(
          dimension: widget.size,
          child: Material(
            color: _hovered ? c.surfaceRaised : c.surface,
            shape: CircleBorder(side: BorderSide(color: c.borderSubtle)),
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: widget.onPressed,
              onHover: (value) => setState(() => _hovered = value),
              onHighlightChanged: (value) => setState(() => _pressed = value),
              child: Stack(
                alignment: Alignment.center,
                children: [
                  Text(
                    widget.digit,
                    style: AppTypography.pinDigit.copyWith(
                      color: c.textPrimary,
                    ),
                  ),
                  if (_PinDigitKey._letters[widget.digit] case final letters?)
                    Positioned(
                      bottom: 8,
                      child: ExcludeSemantics(
                        child: Text(
                          letters,
                          style: AppTypography.tagMono.copyWith(
                            color: c.textTertiary,
                          ),
                        ),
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

class _PinIconKey extends StatelessWidget {
  const _PinIconKey({
    required this.size,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.mirror = false,
  });

  final double size;
  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool mirror;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    button: true,
    enabled: onPressed != null,
    onTap: onPressed,
    excludeSemantics: true,
    child: SizedBox.square(
      dimension: size,
      child: IconButton(
        // The app lock sits above the Router's Overlay. Its semantic label
        // remains available there; a floating tooltip needs a route Overlay.
        tooltip: Overlay.maybeOf(context) == null ? null : label,
        onPressed: onPressed,
        icon: Transform.flip(
          flipX: mirror && Directionality.of(context) == TextDirection.rtl,
          child: Icon(icon, color: context.chroma.textSecondary),
        ),
      ),
    ),
  );
}
