// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../core/utils/markdown_normalizer.dart';
import 'lightweight_markdown.dart';
import '../../../../l10n/app_localizations.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../providers/chat_streaming_controller.dart';

/// Collapsible "Thinking…" pill above an assistant message. The resting
/// state is a small accent-tinted pill (with a pulse dot while streaming);
/// tapping reveals the underlying italic reasoning content in a card.
class ThinkingSection extends ConsumerStatefulWidget {
  final String thinkingContent;
  final bool initiallyExpanded;
  final bool isStreaming;
  final DateTime? startedAt;

  /// Elapsed reasoning duration. When non-null and not streaming, the pill
  /// shows "Thought for Xs" instead of just "Thoughts". Only available for
  /// the live session — historical messages fall back to "Thoughts".
  final Duration? duration;

  const ThinkingSection({
    super.key,
    required this.thinkingContent,
    this.initiallyExpanded = false,
    this.isStreaming = false,
    this.startedAt,
    this.duration,
  });

  @override
  ConsumerState<ThinkingSection> createState() => _ThinkingSectionState();
}

class _ThinkingSectionState extends ConsumerState<ThinkingSection>
    with TickerProviderStateMixin {
  late bool _isExpanded;
  late AnimationController _expandController;
  late final AnimationController _pulseController = AnimationController(
    vsync: this,
    duration: AppMotion.ambient,
  );
  late final AnimationController _chevronController = AnimationController(
    vsync: this,
    duration: AppMotion.med,
  );
  late Animation<double> _expandAnimation;
  Timer? _secondsTimer;

  @override
  void initState() {
    super.initState();
    _isExpanded = widget.initiallyExpanded;

    _expandController = AnimationController(
      vsync: this,
      duration: AppMotion.slow,
    );
    _expandAnimation = CurvedAnimation(
      parent: _expandController,
      curve: AppMotion.easeOut,
    );
    if (_isExpanded) {
      _expandController.value = 1.0;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _expandController, active: _isExpanded);
    AppMotion.syncToggle(context, _chevronController, active: _isExpanded);
    AppMotion.syncRepeating(
      context,
      _pulseController,
      active: widget.isStreaming,
      reverse: true,
      restingValue: 1,
    );
    _syncSecondsTimer();
  }

  @override
  void didUpdateWidget(covariant ThinkingSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isStreaming && !widget.isStreaming) {
      _isExpanded = false;
      AppMotion.syncToggle(context, _expandController, active: false);
      AppMotion.syncToggle(context, _chevronController, active: false);
    }
    AppMotion.syncRepeating(
      context,
      _pulseController,
      active: widget.isStreaming,
      reverse: true,
      restingValue: 1,
    );
    if (oldWidget.isStreaming != widget.isStreaming ||
        oldWidget.startedAt != widget.startedAt) {
      _syncSecondsTimer();
    }
  }

  void _syncSecondsTimer() {
    _secondsTimer?.cancel();
    _secondsTimer = null;
    if (widget.isStreaming) {
      _secondsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    }
  }

  @override
  void dispose() {
    _secondsTimer?.cancel();
    _expandController.dispose();
    _chevronController.dispose();
    _pulseController.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() {
      _isExpanded = !_isExpanded;
      AppMotion.syncToggle(context, _expandController, active: _isExpanded);
      AppMotion.syncToggle(context, _chevronController, active: _isExpanded);
    });
  }

  String _label(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (widget.isStreaming) {
      final startedAt =
          widget.startedAt ??
          ref.watch(
            chatStreamingControllerProvider.select(
              (state) => state.thinkingStartedAt,
            ),
          );
      if (startedAt == null) return l10n.thinking;
      final seconds = DateTime.now().difference(startedAt).inSeconds;
      return '${l10n.thinking} ${l10n.secondsFormat(seconds.clamp(0, 9999))}';
    }
    final d = widget.duration;
    if (d != null && d.inSeconds >= 1) {
      return l10n.thoughtForSeconds(d.inSeconds);
    }
    return l10n.thoughts;
  }

  @override
  Widget build(BuildContext context) {
    final displayThinkingContent = Utf16Sanitizer.prepareForTextLayout(
      widget.thinkingContent,
    );

    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: AppSpacing.s, start: 3),
      child: Stack(
        children: [
          PositionedDirectional(
            start: 3,
            top: 8,
            bottom: 6,
            child: SizedBox(
              width: 1,
              child: ColoredBox(color: context.chroma.borderStrong),
            ),
          ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(
                button: true,
                expanded: _isExpanded,
                child: Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: _toggle,
                    borderRadius: AppRadius.rS,
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 44),
                      padding: const EdgeInsetsDirectional.only(end: 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          AnimatedBuilder(
                            animation: _pulseController,
                            builder: (context, _) => Container(
                              width: 7,
                              height: 7,
                              decoration: BoxDecoration(
                                color: context.chroma.accent.withValues(
                                  alpha: widget.isStreaming
                                      ? .35 + .65 * _pulseController.value
                                      : 1,
                                ),
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                          const SizedBox(width: AppSpacing.s),
                          Text(
                            _label(context),
                            style: AppTypography.chatBody.copyWith(
                              fontSize: 13,
                              color: context.chroma.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                          RotationTransition(
                            turns: Tween(
                              begin: 0.0,
                              end: 0.25,
                            ).animate(_chevronController),
                            child: Transform.scale(
                              scaleX:
                                  Directionality.of(context) ==
                                      TextDirection.rtl
                                  ? -1
                                  : 1,
                              child: Icon(
                                AppIcons.chevronRight,
                                size: 14,
                                color: context.chroma.textTertiary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              SizeTransition(
                sizeFactor: _expandAnimation,
                child: Container(
                  margin: const EdgeInsetsDirectional.only(start: 3, top: 2),
                  padding: const EdgeInsetsDirectional.only(
                    start: 13,
                    top: 4,
                    bottom: 6,
                  ),
                  child: LightweightMarkdown(
                    content: replaceOutsideMarkdownCode(
                      displayThinkingContent,
                      RegExp(r'!\[[^\]]*\]\([^\)]*\)'),
                      (_) => '',
                    ),
                    style: AppTypography.chatBody.copyWith(
                      fontSize: 13,
                      color: context.chroma.textSecondary,
                      height: 1.5,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
