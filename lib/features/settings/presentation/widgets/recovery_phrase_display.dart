// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../core/widgets/interactive.dart';
import '../../data/providers/settings_service_providers.dart';

/// A numbered phrase grid that can conceal its words until the owner reveals it.
class RecoveryPhraseDisplay extends ConsumerStatefulWidget {
  const RecoveryPhraseDisplay({
    super.key,
    required this.words,
    this.initiallyBlurred = false,
    this.onCopied,
    this.onRevealedChanged,
  });

  final List<String> words;
  final bool initiallyBlurred;
  final VoidCallback? onCopied;
  final ValueChanged<bool>? onRevealedChanged;

  @override
  ConsumerState<RecoveryPhraseDisplay> createState() =>
      _RecoveryPhraseDisplayState();
}

class _RecoveryPhraseDisplayState extends ConsumerState<RecoveryPhraseDisplay>
    with SingleTickerProviderStateMixin {
  RecoveryClipboardCopy? _clipboardCopy;
  late bool _isBlurred = widget.initiallyBlurred;
  late final AnimationController _reveal = AnimationController(
    vsync: this,
    duration:
        AppMotionFx.recoveryRevealDelay +
        AppMotionFx.recoveryRevealStagger * (widget.words.length - 1),
    value: widget.initiallyBlurred ? 0 : 1,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context) && !_isBlurred) _reveal.value = 1;
  }

  @override
  void dispose() {
    _clipboardCopy?.retire();
    _reveal.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() => _isBlurred = !_isBlurred);
    if (_isBlurred) {
      _reveal.stop();
      _reveal.value = 0;
    } else if (AppMotion.reduce(context)) {
      _reveal.value = 1;
    } else {
      _reveal.forward(from: 0);
    }
    widget.onRevealedChanged?.call(!_isBlurred);
  }

  Future<void> _copyToClipboard() async {
    if (_isBlurred) return;
    final copy = await ref
        .read(recoveryPhraseClipboardProvider)
        .copyRecoveryPhrase(widget.words.join(' '));
    if (!mounted) {
      copy?.retire();
      return;
    }
    if (copy == null) return;
    _clipboardCopy?.retire();
    _clipboardCopy = copy;
    widget.onCopied?.call();
  }

  SliverGridDelegateWithFixedCrossAxisCount _wordGrid(
    BuildContext context,
    double width,
  ) {
    // Scale the 120 dp minimum word cell with the phrase so large text
    // wraps the grid before a recovery word would be shortened.
    final fontSize = AppTypography.mono.fontSize!;
    final scale = MediaQuery.textScalerOf(context).scale(fontSize) / fontSize;
    const gap = 8.0;
    final columns = ((width + gap) / (120 * scale + gap)).floor();
    return SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: columns.clamp(1, width >= 540 ? 3 : 2),
      mainAxisSpacing: gap,
      crossAxisSpacing: gap,
      mainAxisExtent: 40,
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.yourRecoveryPhrase),
        Container(
          decoration: BoxDecoration(
            color: c.surface,
            borderRadius: AppRadius.rM,
            border: Border.all(color: c.borderSubtle),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(16),
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    return GridView.builder(
                      shrinkWrap: true,
                      padding: EdgeInsets.zero,
                      physics: const NeverScrollableScrollPhysics(),
                      gridDelegate: _wordGrid(context, constraints.maxWidth),
                      itemCount: widget.words.length,
                      itemBuilder: (context, index) => AnimatedBuilder(
                        animation: _reveal,
                        builder: (context, _) {
                          final start =
                              index *
                              AppMotionFx.recoveryRevealStagger.inMilliseconds;
                          final elapsed =
                              _reveal.value * _reveal.duration!.inMilliseconds;
                          final progress = _isBlurred
                              ? 0.0
                              : ((elapsed - start) /
                                        AppMotionFx
                                            .recoveryRevealDelay
                                            .inMilliseconds)
                                    .clamp(0.0, 1.0);
                          final blurProgress = _isBlurred
                              ? 0.0
                              : ((elapsed - start) /
                                        AppMotion.slow.inMilliseconds)
                                    .clamp(0.0, 1.0);
                          return _WordCard(
                            key: ValueKey('recovery-word-$index'),
                            index: index + 1,
                            word: widget.words[index],
                            blurred: _isBlurred,
                            progress: AppMotion.easeOut.transform(progress),
                            blurProgress: AppMotion.easeOut.transform(
                              blurProgress,
                            ),
                          );
                        },
                      ),
                    );
                  },
                ),
              ),
              Divider(height: 1, color: c.borderSubtle),
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 16, 16),
                child: Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    Interactive(
                      style: InteractiveStyle.dialogPrimary,
                      onTap: _toggle,
                      semanticLabel: _isBlurred
                          ? l10n.showPhrase
                          : l10n.hidePhrase,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _isBlurred
                                ? AppIcons.visibility
                                : AppIcons.visibilityOff,
                            size: 18,
                          ),
                          const SizedBox(width: AppSpacing.s),
                          Flexible(
                            child: Text(
                              _isBlurred ? l10n.showPhrase : l10n.hidePhrase,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (!_isBlurred)
                      Interactive(
                        style: InteractiveStyle.dialogGhost,
                        onTap: _copyToClipboard,
                        semanticLabel: l10n.copyAll,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(AppIcons.copy, size: 18),
                            const SizedBox(width: AppSpacing.s),
                            Flexible(child: Text(l10n.copyAll)),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _WordCard extends StatelessWidget {
  const _WordCard({
    super.key,
    required this.index,
    required this.word,
    required this.blurred,
    required this.progress,
    required this.blurProgress,
  });

  final int index;
  final String word;
  final bool blurred;
  final double progress;
  final double blurProgress;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      label: blurred ? '$index' : '$index $word',
      child: ExcludeSemantics(
        child: Transform.translate(
          offset: Offset(0, blurred ? 0 : 6 * (1 - progress)),
          child: Opacity(
            opacity: blurred ? .6 : .6 + .4 * progress,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: c.surfaceRaised,
                borderRadius: BorderRadius.circular(AppRadius.button),
              ),
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(10, 0, 8, 0),
                child: Row(
                  children: [
                    SizedBox(
                      width: MediaQuery.textScalerOf(context).scale(22),
                      child: Text(
                        '$index',
                        style: AppTypography.metaMono.copyWith(
                          color: c.textDisabled,
                        ),
                      ),
                    ),
                    Expanded(
                      child: ClipRect(
                        child: ImageFiltered(
                          imageFilter: ImageFilter.blur(
                            sigmaX: 6 * (1 - blurProgress),
                            sigmaY: 6 * (1 - blurProgress),
                          ),
                          child: Text(
                            word,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.mono.copyWith(
                              color: c.textPrimary,
                            ),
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
      ),
    );
  }
}
