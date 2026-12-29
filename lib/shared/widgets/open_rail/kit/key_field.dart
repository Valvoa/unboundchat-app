// SPDX-License-Identifier: MIT
import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import 'shake.dart';

/// Validation state of a provider API-key input.
enum KeyFieldState { idle, busy, ok, bad }

/// Secure monospace input with validation feedback and a visibility control.
class KeyField extends StatefulWidget {
  const KeyField({
    required this.controller,
    this.label,
    this.hint,
    this.state = KeyFieldState.idle,
    this.obscure = true,
    this.showVisibilityToggle = true,
    this.keyboardType = TextInputType.visiblePassword,
    this.onChanged,
    this.focusNode,
    this.shakeController,
    this.showLabel,
    this.hideLabel,
    this.onSubmitted,
    this.textInputAction,
    this.autofocus = false,
    this.enabled = true,
    super.key,
  });

  final TextEditingController controller;
  final String? label;
  final String? hint;
  final KeyFieldState state;
  final bool obscure;
  final bool showVisibilityToggle;
  final TextInputType keyboardType;
  final ValueChanged<String>? onChanged;
  final FocusNode? focusNode;
  final ShakeController? shakeController;

  /// Localized visibility action for non-API secrets; defaults to API-key copy.
  final String? showLabel;

  /// Localized conceal action for non-API secrets; defaults to API-key copy.
  final String? hideLabel;
  final ValueChanged<String>? onSubmitted;
  final TextInputAction? textInputAction;
  final bool autofocus;
  final bool enabled;

  @override
  State<KeyField> createState() => _KeyFieldState();
}

class _KeyFieldState extends State<KeyField>
    with SingleTickerProviderStateMixin {
  late final AnimationController _scan = AnimationController(
    vsync: this,
    duration: AppMotionFx.keyScan,
  );
  late final FocusNode _ownFocus = FocusNode();
  late final ShakeController _ownShake = ShakeController();
  bool _visible = false;

  FocusNode get _focus => widget.focusNode ?? _ownFocus;
  ShakeController get _shake => widget.shakeController ?? _ownShake;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
    _visible = !widget.obscure;
  }

  void _focusChanged() => setState(() {});
  void _toggleVisibility() => setState(() => _visible = !_visible);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _scan,
      active:
          widget.state == KeyFieldState.busy &&
          TickerMode.valuesOf(context).enabled,
    );
  }

  @override
  void didUpdateWidget(KeyField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _ownFocus).removeListener(_focusChanged);
      _focus.addListener(_focusChanged);
    }
    if (oldWidget.obscure != widget.obscure) _visible = !widget.obscure;
    if (widget.state == KeyFieldState.bad &&
        oldWidget.state != KeyFieldState.bad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _shake.shake();
      });
    }
    AppMotion.syncRepeating(
      context,
      _scan,
      active:
          widget.state == KeyFieldState.busy &&
          TickerMode.valuesOf(context).enabled,
    );
  }

  @override
  void dispose() {
    _focus.removeListener(_focusChanged);
    _ownFocus.dispose();
    _ownShake.dispose();
    _scan.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final visibilityLabel = _visible
        ? widget.hideLabel ?? l10n.hideApiKey
        : widget.showLabel ?? l10n.showApiKey;
    final focused = _focus.hasFocus;
    final border = switch (widget.state) {
      KeyFieldState.bad => c.danger,
      KeyFieldState.ok => c.success.withValues(alpha: .55),
      _ => focused ? c.accent : c.borderSubtle,
    };
    return ShakeTransition(
      controller: _shake,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.label case final text?) ...[
            ExcludeSemantics(
              child: Text(
                text,
                style: AppTypography.controlValue.copyWith(
                  color: c.textTertiary,
                ),
              ),
            ),
            const SizedBox(height: 6),
          ],
          AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            constraints: const BoxConstraints(
              minHeight: AppLayout.hitTarget + 10,
            ),
            decoration: BoxDecoration(
              color: c.surfaceRaised,
              borderRadius: AppRadius.rS,
              border: Border.all(color: border),
              boxShadow: focused ? AppElevation.focusRing(c) : null,
            ),
            child: Stack(
              alignment: AlignmentDirectional.centerStart,
              children: [
                if (widget.state == KeyFieldState.busy)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: ClipRRect(
                        borderRadius: AppRadius.rS,
                        child: LayoutBuilder(
                          builder: (context, constraints) => AnimatedBuilder(
                            animation: _scan,
                            builder: (context, _) => Stack(
                              children: [
                                PositionedDirectional(
                                  start:
                                      constraints.maxWidth *
                                      (AppMotion.reduce(context)
                                          ? .35
                                          : -.3 +
                                                1.3 *
                                                    AppMotion.easeInOut
                                                        .transform(
                                                          _scan.value,
                                                        )),
                                  top: 0,
                                  bottom: 0,
                                  width: constraints.maxWidth * .3,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      gradient: c.keyScanGradient,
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
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(12, 2, 2, 2),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Expanded(
                        child: Semantics(
                          label: widget.label,
                          child: SizedBox(
                            height: 40,
                            child: Align(
                              alignment: Alignment.center,
                              child: TextField(
                                controller: widget.controller,
                                focusNode: _focus,
                                autofocus: widget.autofocus,
                                enabled: widget.enabled,
                                readOnly: widget.state == KeyFieldState.busy,
                                onSubmitted: widget.onSubmitted,
                                onChanged: widget.onChanged,
                                textInputAction: widget.textInputAction,
                                // The collapsed decorator has no label; top-align its
                                // line so the glyphs sit at the frame's visual center.
                                textAlignVertical: TextAlignVertical.top,
                                strutStyle: StrutStyle.fromTextStyle(
                                  AppTypography.keyMono,
                                  height: 1,
                                  forceStrutHeight: true,
                                ),
                                cursorColor: c.accent,
                                obscureText: !_visible,
                                keyboardType: widget.keyboardType,
                                enableIMEPersonalizedLearning: false,
                                textDirection: TextDirection.ltr,
                                enableSuggestions: false,
                                autocorrect: false,
                                style: AppTypography.keyMono.copyWith(
                                  color: c.textPrimary,
                                ),
                                decoration: InputDecoration(
                                  hintText: widget.hint,
                                  hintStyle: AppTypography.keyMono.copyWith(
                                    color: c.textDisabled,
                                  ),
                                  filled: false,
                                  fillColor: Colors.transparent,
                                  isCollapsed: true,
                                  contentPadding: EdgeInsets.zero,
                                  border: InputBorder.none,
                                  enabledBorder: InputBorder.none,
                                  focusedBorder: InputBorder.none,
                                  errorBorder: InputBorder.none,
                                  focusedErrorBorder: InputBorder.none,
                                  disabledBorder: InputBorder.none,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      if (widget.showVisibilityToggle) ...[
                        const SizedBox(width: 6),
                        Semantics(
                          container: true,
                          button: true,
                          toggled: _visible,
                          label: visibilityLabel,
                          onTap: _toggleVisibility,
                          excludeSemantics: true,
                          child: IconButton(
                            constraints: const BoxConstraints(
                              minHeight: AppLayout.hitTarget,
                              minWidth: AppLayout.hitTarget,
                            ),
                            onPressed: _toggleVisibility,
                            icon: Icon(
                              _visible
                                  ? AppIcons.visibilityOffOutlined
                                  : AppIcons.visibilityOutlined,
                              size: 18,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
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
}

/// Multiline private-key input. Concealed state never mounts an editable secret.
class PrivateKeyField extends StatefulWidget {
  const PrivateKeyField({
    required this.controller,
    required this.onPaste,
    required this.onChooseFile,
    this.errorText,
    this.enabled = true,
    this.onVisibilityChanged,
    super.key,
  });

  final TextEditingController controller;
  final VoidCallback onPaste;
  final VoidCallback onChooseFile;
  final String? errorText;
  final bool enabled;
  final ValueChanged<bool>? onVisibilityChanged;

  @override
  State<PrivateKeyField> createState() => PrivateKeyFieldState();
}

class PrivateKeyFieldState extends State<PrivateKeyField>
    with WidgetsBindingObserver {
  bool _shown = false;

  void conceal() {
    if (_shown && mounted) _setShown(false);
  }

  void _setShown(bool shown) {
    if (_shown == shown) return;
    widget.onVisibilityChanged?.call(shown);
    setState(() => _shown = shown);
  }

  @override
  void initState() {
    super.initState();
    widget.onVisibilityChanged?.call(false);
    WidgetsBinding.instance.addObserver(this);
    widget.controller.addListener(_changed);
  }

  void _changed() {
    if (widget.controller.text.isEmpty && _shown) {
      _shown = false;
      widget.onVisibilityChanged?.call(false);
    }
    if (mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) conceal();
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    if (event.state == ViewFocusState.unfocused) conceal();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (ModalRoute.of(context)?.isCurrent == false ||
        !TickerMode.valuesOf(context).enabled) {
      if (_shown) widget.onVisibilityChanged?.call(false);
      _shown = false;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final text = widget.controller.text;
    final filled = text.isNotEmpty;
    final label = RegExp(
      r'-----BEGIN ([A-Z0-9 ]*PRIVATE KEY)-----',
    ).firstMatch(text)?.group(1);
    final type = switch (label) {
      'OPENSSH PRIVATE KEY' => 'OpenSSH',
      'RSA PRIVATE KEY' => 'RSA',
      'EC PRIVATE KEY' => 'EC',
      'DSA PRIVATE KEY' => 'DSA',
      _ => 'PEM',
    };
    final lines = l10n.sshPrivateKeyLines(text.trim().split('\n').length);
    Widget action(String label, VoidCallback callback) => TextButton(
      style: TextButton.styleFrom(
        minimumSize: const Size(AppLayout.hitTarget, AppLayout.hitTarget),
      ),
      onPressed: widget.enabled ? callback : null,
      child: Text(label),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.sshPrivateKey,
          style: AppTypography.controlValue.copyWith(color: c.textTertiary),
        ),
        const SizedBox(height: AppSpacing.s),
        Container(
          padding: const EdgeInsets.all(AppSpacing.s),
          decoration: BoxDecoration(
            color: c.surfaceRaised,
            borderRadius: AppRadius.rS,
            border: Border.all(
              color: widget.errorText == null ? c.borderSubtle : c.danger,
            ),
          ),
          child: !filled
              ? Wrap(
                  children: [
                    action(l10n.sshPrivateKeyPaste, widget.onPaste),
                    action(l10n.sshPrivateKeyChooseFile, widget.onChooseFile),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_shown)
                      TextField(
                        controller: widget.controller,
                        enabled: widget.enabled,
                        minLines: 4,
                        maxLines: 12,
                        keyboardType: TextInputType.multiline,
                        enableSuggestions: false,
                        autocorrect: false,
                        enableIMEPersonalizedLearning: false,
                        textDirection: TextDirection.ltr,
                        style: AppTypography.keyMono.copyWith(
                          color: c.textPrimary,
                        ),
                        decoration: InputDecoration(
                          border: InputBorder.none,
                          labelText: l10n.sshPrivateKey,
                        ),
                      )
                    else
                      Row(
                        children: [
                          Expanded(
                            child: Semantics(
                              label:
                                  '${l10n.sshPrivateKeyAdded}, $type, $lines',
                              excludeSemantics: true,
                              child: Row(
                                children: [
                                  Icon(
                                    AppIcons.lockOutline,
                                    color: c.textSecondary,
                                  ),
                                  const SizedBox(width: AppSpacing.s),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          l10n.sshPrivateKeyAdded,
                                          style: AppTypography.controlValue
                                              .copyWith(color: c.textPrimary),
                                        ),
                                        Text(
                                          '$type · $lines',
                                          style: AppTypography.supporting
                                              .copyWith(color: c.textSecondary),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          action(l10n.sshPrivateKeyShow, () => _setShown(true)),
                          action(l10n.clear, () {
                            _setShown(false);
                            widget.controller.clear();
                          }),
                        ],
                      ),
                    if (_shown)
                      Wrap(
                        alignment: WrapAlignment.end,
                        children: [
                          action(
                            _shown
                                ? l10n.sshPrivateKeyHide
                                : l10n.sshPrivateKeyShow,
                            () => _setShown(!_shown),
                          ),
                          action(l10n.clear, () {
                            _setShown(false);
                            widget.controller.clear();
                          }),
                        ],
                      ),
                  ],
                ),
        ),
        if (widget.errorText case final error?)
          Text(
            error,
            style: AppTypography.supporting.copyWith(color: c.danger),
          ),
      ],
    );
  }
}
