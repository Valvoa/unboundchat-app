// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import 'copy_morph_icon.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/syntax_chroma.dart';
import '../markdown_code_highlight.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../data/providers/chat_utility_providers.dart';

/// Fenced code shared by ordinary and Hermes chat. Raw code is kept separate
/// from layout text and cached syntax tokens, so copying never adds a ZWSP.
class SharedCodeBlock extends ConsumerStatefulWidget {
  const SharedCodeBlock({
    super.key,
    required this.language,
    required this.code,
    this.keySuffix,
    this.initiallyWrapped = false,
    this.keyPrefix = 'hermes-rich-code',
    this.selectableBody = false,
    this.freshArrival = false,
    this.isStreaming = false,
    this.filename,
  });

  final String language;
  final String code;
  final bool isStreaming;
  final String? filename;

  /// Disambiguates this block's widget keys from a sibling's.
  ///
  /// The keys are suffixed with the language, which is the EMPTY string for
  /// every unlabelled block, so several unlabelled blocks in one message would
  /// otherwise all answer to the same key. Callers that mount more than one
  /// pass a unique suffix; omitting it keeps the historical key exactly.
  final String? keySuffix;

  /// Starts soft-wrapped. A block the user deliberately opened to read a whole
  /// command should show all of it without a second tap.
  final bool initiallyWrapped;

  /// Namespaces stable control keys for each chat surface.
  final String keyPrefix;

  /// Keeps ordinary chat code selectable on mobile.
  final bool selectableBody;

  /// New assistant blocks reveal each line once; history remains selectable.
  final bool freshArrival;

  @override
  ConsumerState<SharedCodeBlock> createState() => _SharedCodeBlockState();
}

class _SharedCodeBlockState extends ConsumerState<SharedCodeBlock> {
  late bool _wrapped = widget.initiallyWrapped;
  String get _displaySource => widget.code.endsWith('\n')
      ? widget.code.substring(0, widget.code.length - 1)
      : widget.code;
  Future<List<CodeToken>>? _highlight;
  bool _streaming = false;
  late bool _revealComplete = !widget.freshArrival;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _streaming = widget.isStreaming || MarkdownCodeFence.streamingOf(context);
    _updateHighlight();
  }

  void _updateHighlight() {
    _highlight = _streaming
        ? null
        : CodeHighlightCache.shared.highlight(widget.code, widget.language);
  }

  // A Listener observes raw pointer events
  // without joining the gesture arena, so it never competes with (and can
  // never swallow) the surrounding SelectionArea's tap-to-place-cursor,
  // drag-to-select, or long-press-to-select-word gestures.
  int? _activePointer;
  Offset? _pointerDownPosition;
  bool _pointerMoved = false;
  bool _longPressElapsed = false;
  Timer? _longPressTimer;
  Timer? _copyRevert;
  bool _copied = false;

  void _handlePointerDown(PointerDownEvent event) {
    if (_activePointer != null || event.buttons == kSecondaryMouseButton) {
      return;
    }
    _activePointer = event.pointer;
    _pointerDownPosition = event.position;
    _pointerMoved = false;
    _longPressElapsed = false;
    _longPressTimer?.cancel();
    _longPressTimer = Timer(kLongPressTimeout, () {
      _longPressElapsed = true;
    });
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.pointer != _activePointer || _pointerDownPosition == null) {
      return;
    }
    final delta = event.position - _pointerDownPosition!;
    if (delta.distanceSquared > kTouchSlop * kTouchSlop) {
      _pointerMoved = true;
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.pointer != _activePointer) return;
    final isTap = !_pointerMoved && !_longPressElapsed;
    _resetPointer();
    if (isTap && mounted) _toggleWrap();
  }

  void _resetPointer() {
    _activePointer = null;
    _pointerDownPosition = null;
    _pointerMoved = false;
    _longPressTimer?.cancel();
    _longPressTimer = null;
    _longPressElapsed = false;
  }

  void _toggleWrap() {
    setState(() => _wrapped = !_wrapped);
  }

  @override
  void didUpdateWidget(covariant SharedCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    _streaming = widget.isStreaming || MarkdownCodeFence.streamingOf(context);
    if (widget.freshArrival && widget.code != oldWidget.code) {
      _revealComplete = false;
    }
    if (widget.code != oldWidget.code ||
        widget.language != oldWidget.language ||
        widget.isStreaming != oldWidget.isStreaming) {
      _updateHighlight();
    }
  }

  @override
  void dispose() {
    _longPressTimer?.cancel();
    _copyRevert?.cancel();
    super.dispose();
  }

  Future<void> _copy(BuildContext context, BuildContext targetContext) async {
    final l10n = AppLocalizations.of(context)!;
    try {
      await ref
          .read(chatClipboardControllerProvider)
          .copyPlainText(widget.code);
      if (context.mounted) {
        setState(() => _copied = true);
        PixelFx.burstAt(
          context,
          target: targetContext,
          spec: PixelBurst.codeCopy,
        );
        _copyRevert?.cancel();
        _copyRevert = Timer(AppMotionFx.copyRevert, () {
          if (mounted) setState(() => _copied = false);
        });
        AppFeedback.success(
          context,
          l10n.copiedToClipboard,
          placement: ToastPlacement.aboveComposer,
        );
      }
    } catch (error) {
      if (context.mounted) AppFeedback.error(context, l10n.unknownError);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final label = widget.language.trim();
    final filename =
        widget.filename ?? label.split(RegExp(r'\s+')).skip(1).firstOrNull;
    final languageKey = widget.keySuffix ?? widget.language.toLowerCase();
    final textStyle = AppTypography.mono.copyWith(
      fontSize: 12.5,
      fontWeight: FontWeight.w400,
      letterSpacing: 0,
      height: 1.65,
      color: context.chroma.textPrimary,
    );
    final toggleLabel = _wrapped
        ? l10n.agentRunPaneCollapse
        : l10n.agentRunPaneExpand;
    final bodyKey = ValueKey('${widget.keyPrefix}-body-$languageKey');
    final codeText = FutureBuilder<List<CodeToken>>(
      future: _highlight,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          AppLogger.instance.event(
            LogEvents.uiSectionUnavailable,
            fields: {
              'entityKind': LogValue.token('code_highlight'),
              'errorRuntimeType': LogValue.errorType(snapshot.error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: snapshot.error,
          );
        }
        return _codeLines(
          context,
          bodyKey,
          snapshot.connectionState == ConnectionState.done
              ? snapshot.data ?? [(text: widget.code, scope: null)]
              : [(text: widget.code, scope: null)],
          textStyle,
        );
      },
    );
    final wrapButton = _HeaderIconButton(
      keyValue: '${widget.keyPrefix}-wrap-$languageKey',
      tooltip: toggleLabel,
      semanticLabel: toggleLabel,
      icon: _wrapped ? AppIcons.expandLess : AppIcons.expandMore,
      onPressed: _toggleWrap,
    );
    final copyButton = Builder(
      builder: (buttonContext) => _HeaderIconButton(
        keyValue: '${widget.keyPrefix}-copy-$languageKey',
        tooltip: l10n.copy,
        semanticLabel: _copied ? l10n.copiedToClipboard : l10n.copy,
        icon: _copied ? AppIcons.check : AppIcons.copy,
        copied: _copied,
        copyMorph: true,
        color: _copied ? context.chroma.success : null,
        onPressed: () => unawaited(_copy(context, buttonContext)),
      ),
    );

    final visibleCode = _revealComplete || AppMotion.reduce(context)
        ? codeText
        : _revealingCode(
            Utf16Sanitizer.prepareForTextLayout(_displaySource),
            textStyle,
          );
    final codeArea = Padding(
      padding: EdgeInsets.only(
        left: 0,
        top: AppSpacing.m,
        bottom: AppSpacing.m,
        right: label.isEmpty && filename == null ? 88 : AppSpacing.m,
      ),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: _wrapped
            ? Align(alignment: Alignment.topLeft, child: visibleCode)
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: visibleCode,
              ),
      ),
    );

    final body = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _handlePointerDown,
      onPointerMove: _handlePointerMove,
      onPointerUp: _handlePointerUp,
      onPointerCancel: (_) => _resetPointer(),
      child: codeArea,
    );

    return Container(
      key: ValueKey('${widget.keyPrefix}-$languageKey'),
      width: double.infinity,
      clipBehavior: Clip.hardEdge,
      decoration: BoxDecoration(
        color: context.chroma.canvas,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: label.isEmpty && filename == null
          ? Stack(
              children: [
                body,
                PositionedDirectional(
                  top: 0,
                  end: 0,
                  child: Wrap(children: [wrapButton, copyButton]),
                ),
              ],
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
                  // Wrap (not Row) all the way down: a Row hard-overflows
                  // (RenderFlex assertion) when a non-flex child's natural size
                  // exceeds the space left after its flex siblings, because Flex
                  // measures non-flex children with an unbounded main axis
                  // regardless of the parent's real width. That happens for real
                  // in extreme cases where an ancestor auto-scale widget squeezes
                  // this whole block below ~88px (two 44px touch targets). Wrap
                  // has no such assertion: it always respects the incoming max
                  // width and drops overflow to a new line instead, so both
                  // buttons stay tappable at their full accessible size.
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    runSpacing: AppSpacing.xs,
                    children: [
                      Wrap(
                        spacing: AppSpacing.s,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.xs,
                            ),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: context.chroma.surface,
                                border: Border.all(
                                  color: context.chroma.borderSubtle,
                                ),
                                borderRadius: BorderRadius.circular(
                                  AppRadius.badge,
                                ),
                              ),
                              child: Text(
                                Utf16Sanitizer.prepareForTextLayout(
                                  label.isEmpty
                                      ? l10n.agentArtifactsTypePlainText
                                      : label
                                            .split(RegExp(r'\s+'))
                                            .first
                                            .toUpperCase(),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.mono.copyWith(
                                  fontSize: 11,
                                  height: 1.2,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: 0,
                                  color: context.chroma.textSecondary,
                                ),
                              ),
                            ),
                          ),
                          if (filename != null)
                            Text(
                              Utf16Sanitizer.prepareForTextLayout(filename),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.mono.copyWith(
                                fontSize: 12,
                                letterSpacing: 0,
                                color: context.chroma.textTertiary,
                              ),
                            ),
                        ],
                      ),
                      Wrap(children: [wrapButton, copyButton]),
                    ],
                  ),
                ),
                Divider(height: 1, color: context.chroma.borderSubtle),
                body,
              ],
            ),
    );
  }

  Widget _codeLines(
    BuildContext context,
    Key key,
    List<CodeToken> tokens,
    TextStyle style,
  ) {
    final display = _displaySource;
    final spans = <InlineSpan>[];
    var remaining = display.length;
    for (final token in tokens) {
      if (remaining <= 0) break;
      final visible = token.text.length > remaining
          ? token.text.substring(0, remaining)
          : token.text;
      remaining -= visible.length;
      spans.add(
        TextSpan(
          text: Utf16Sanitizer.prepareForTextLayout(visible),
          style: context.chroma.syntaxStyle(token.scope, token: token.text),
        ),
      );
    }
    final code = TextSpan(style: style, children: spans);
    final strut = StrutStyle.fromTextStyle(style, forceStrutHeight: true);
    final text = widget.selectableBody
        ? tokens.every((token) => token.scope == null)
              ? SelectableText(
                  Utf16Sanitizer.prepareForTextLayout(display),
                  key: key,
                  style: style,
                  strutStyle: strut,
                )
              : SelectableText.rich(
                  code,
                  key: key,
                  style: style,
                  strutStyle: strut,
                )
        : Text.rich(
            code,
            key: key,
            style: style,
            strutStyle: strut,
            softWrap: _wrapped,
          );
    Widget withGutter(double maxWidth) {
      final scaler = MediaQuery.textScalerOf(context);
      final lineCount = display.split('\n').length;
      final painter = TextPainter(
        text: TextSpan(text: '$lineCount', style: style),
        textDirection: TextDirection.ltr,
        textScaler: scaler,
        strutStyle: strut,
      )..layout();
      final gutterWidth = (painter.width + 10).clamp(
        30.0 * scaler.scale(12.5) / 12.5,
        double.infinity,
      );
      if (_wrapped && maxWidth <= gutterWidth + AppSpacing.m) {
        painter.dispose();
        return text;
      }
      final labels = <String>[];
      if (_wrapped) {
        painter.text = code;
        painter.layout(maxWidth: maxWidth - gutterWidth);
        var number = 1;
        var continuation = false;
        for (final line in painter.computeLineMetrics()) {
          labels.add(continuation ? '' : '$number');
          continuation = !line.hardBreak;
          if (line.hardBreak) {
            number++;
          }
        }
      } else {
        labels.addAll(List.generate(lineCount, (index) => '${index + 1}'));
      }
      painter.dispose();
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SelectionContainer.disabled(
            child: ExcludeSemantics(
              child: SizedBox(
                width: gutterWidth,
                child: Padding(
                  padding: const EdgeInsetsDirectional.only(end: 10),
                  child: Text(
                    labels.join('\n'),
                    textAlign: TextAlign.end,
                    softWrap: false,
                    strutStyle: strut,
                    style: style.copyWith(color: context.chroma.textDisabled),
                  ),
                ),
              ),
            ),
          ),
          if (_wrapped) Flexible(child: text) else text,
        ],
      );
    }

    return _wrapped
        ? LayoutBuilder(
            builder: (context, constraints) => withGutter(constraints.maxWidth),
          )
        : withGutter(double.infinity);
  }

  Widget _revealingCode(String code, TextStyle style) {
    final lines = code.split('\n');
    final duration =
        AppMotionFx.codeLineReveal +
        AppMotionFx.codeLineStagger * ((lines.length - 1).clamp(0, 24));
    return TweenAnimationBuilder<double>(
      key: ValueKey('code-line-reveal-${widget.keyPrefix}-${widget.code}'),
      tween: Tween(begin: 0, end: 1),
      duration: duration,
      onEnd: () {
        if (mounted) setState(() => _revealComplete = true);
      },
      builder: (context, progress, _) {
        final elapsed = progress * duration.inMicroseconds;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var index = 0; index < lines.length; index++)
              Builder(
                builder: (context) {
                  final value = AppMotion.easeOut.transform(
                    ((elapsed -
                                index.clamp(0, 24) *
                                    AppMotionFx
                                        .codeLineStagger
                                        .inMicroseconds) /
                            AppMotionFx.codeLineReveal.inMicroseconds)
                        .clamp(0.0, 1.0),
                  );
                  return Opacity(
                    opacity: value,
                    child: ClipRect(
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        widthFactor: value,
                        child: Text(lines[index], style: style),
                      ),
                    ),
                  );
                },
              ),
          ],
        );
      },
    );
  }
}

/// A 44x44 logical-pixel icon button used in the code block header.
///
/// Mirrors `_MiniIconButton` in `chat_agent_run_card.dart`: a
/// [Semantics]-labelled, tooltip-carrying square hit target around a small
/// icon, sized to the platform's minimum touch target regardless of the
/// visual icon size.
class _HeaderIconButton extends StatelessWidget {
  const _HeaderIconButton({
    required this.keyValue,
    required this.tooltip,
    required this.semanticLabel,
    required this.icon,
    this.copied = false,
    this.copyMorph = false,
    this.color,
    required this.onPressed,
  });

  final String keyValue;
  final String tooltip;
  final String semanticLabel;
  final IconData icon;
  final bool copied;
  final bool copyMorph;
  final Color? color;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      key: ValueKey(keyValue),
      button: true,
      excludeSemantics: true,
      label: semanticLabel,
      onTap: onPressed,
      child: Tooltip(
        message: tooltip,
        child: SizedBox(
          width: 44,
          height: 44,
          child: IconButton(
            onPressed: onPressed,
            icon: copyMorph
                ? CopyMorphIcon(
                    copied: copied,
                    color: color ?? context.chroma.textTertiary,
                  )
                : Icon(icon, size: 16),
            color: color ?? context.chroma.textTertiary,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
          ),
        ),
      ),
    );
  }
}
