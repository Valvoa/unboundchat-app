// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/typography.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Palette-tinted text field shared by every settings form (API keys, auth,
/// recovery phrase entry, endpoint config).
///
/// A semantic surface with a subtle border that becomes accent-colored on
/// focus and rose on error. Hosts a [TextFormField] internally so callers can
/// supply a [validator] and rely on the parent [Form] for orchestration.
///
/// The error state is painted by the container itself; the inner
/// `TextFormField` suppresses Material's default error text (we render the
/// caller-provided error below the field instead) so the surrounding form
/// keeps its rhythm regardless of whether the field is currently valid.
class SettingsTextField extends StatefulWidget {
  final TextEditingController controller;
  final String hintText;
  final IconData? prefixIcon;
  final Widget? suffix;
  final bool obscureText;
  final bool secretInput;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final FormFieldValidator<String>? validator;
  final bool enabled;
  final bool autofocus;
  final int? maxLength;
  final Color? stateBorderColor;

  const SettingsTextField({
    super.key,
    required this.controller,
    required this.hintText,
    this.prefixIcon,
    this.suffix,
    this.obscureText = false,
    this.secretInput = false,
    this.keyboardType,
    this.textInputAction,
    this.onChanged,
    this.onSubmitted,
    this.validator,
    this.enabled = true,
    this.autofocus = false,
    this.maxLength,
    this.stateBorderColor,
  });

  @override
  State<SettingsTextField> createState() => _SettingsTextFieldState();
}

class _SettingsTextFieldState extends State<SettingsTextField> {
  late final FocusNode _focusNode;
  bool _focused = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    _focusNode.addListener(_onFocusChange);
  }

  void _onFocusChange() {
    if (_focused != _focusNode.hasFocus) {
      setState(() => _focused = _focusNode.hasFocus);
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasError = _errorText != null;
    final borderColor =
        widget.stateBorderColor ??
        (hasError
            ? context.chroma.danger
            : (_focused ? context.chroma.accent : context.chroma.borderSubtle));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Opacity(
          opacity: widget.enabled ? 1.0 : 0.5,
          child: AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: AppRadius.rS,
              border: Border.all(color: borderColor, width: 1),
            ),
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
            child: Row(
              children: [
                if (widget.prefixIcon != null) ...[
                  Icon(
                    widget.prefixIcon,
                    size: 18,
                    color: context.chroma.textTertiary,
                  ),
                  const SizedBox(width: AppSpacing.s),
                ],
                Expanded(
                  child: TextFormField(
                    controller: widget.controller,
                    focusNode: _focusNode,
                    enabled: widget.enabled,
                    obscureText: widget.obscureText,
                    keyboardType: widget.secretInput
                        ? TextInputType.visiblePassword
                        : widget.keyboardType,
                    autocorrect: !widget.secretInput,
                    enableSuggestions: !widget.secretInput,
                    enableIMEPersonalizedLearning: !widget.secretInput,
                    textInputAction: widget.textInputAction,
                    autofocus: widget.autofocus,
                    maxLength: widget.maxLength,
                    onChanged: (v) {
                      if (_errorText != null) {
                        setState(() => _errorText = null);
                      }
                      widget.onChanged?.call(v);
                    },
                    onFieldSubmitted: widget.onSubmitted,
                    validator: widget.validator == null
                        ? null
                        : (value) {
                            final error = widget.validator!(value);
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted && _errorText != error) {
                                setState(() => _errorText = error);
                              }
                            });
                            return error;
                          },
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 14,
                      color: context.chroma.textPrimary,
                      height: 1.4,
                    ),
                    cursorColor: context.chroma.accent,
                    decoration: InputDecoration(
                      isCollapsed: true,
                      contentPadding: const EdgeInsets.symmetric(vertical: 14),
                      border: InputBorder.none,
                      errorBorder: InputBorder.none,
                      focusedErrorBorder: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      disabledBorder: InputBorder.none,
                      filled: false,
                      fillColor: Colors.transparent,
                      counterText: '',
                      errorStyle: const TextStyle(height: 0, fontSize: 0),
                      hintText: widget.hintText,
                      hintStyle: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 14,
                        color: context.chroma.textDisabled,
                        height: 1.4,
                      ),
                    ),
                  ),
                ),
                if (widget.suffix != null) ...[
                  const SizedBox(width: AppSpacing.xs),
                  widget.suffix!,
                ],
              ],
            ),
          ),
        ),
        if (hasError)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s),
            child: Text(
              _errorText!,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.danger,
                height: 1.4,
              ),
            ),
          ),
      ],
    );
  }
}
