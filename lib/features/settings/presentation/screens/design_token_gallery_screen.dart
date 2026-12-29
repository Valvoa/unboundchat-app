// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// Internal design-language reference.
///
/// This screen is intentionally technical and English-only: it is reachable
/// solely from the developer-mode settings row and exists for visual QA,
/// golden baselines, and future token migrations.
class DesignTokenGalleryScreen extends StatelessWidget {
  const DesignTokenGalleryScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Scaffold(
      backgroundColor: chroma.canvas,
      appBar: AppBar(
        backgroundColor: chroma.chrome,
        foregroundColor: chroma.textPrimary,
        title: Text(
          'Design tokens · v${AppChroma.version}',
          style: AppTypography.screenTitle.copyWith(color: chroma.textPrimary),
        ),
      ),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final wide = constraints.maxWidth >= 900;
            return SingleChildScrollView(
              key: const ValueKey('design_token_gallery_scroll'),
              padding: EdgeInsets.all(wide ? AppSpacing.xl : AppSpacing.l),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 1120),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const _GalleryIntro(),
                      const SizedBox(height: AppSpacing.xl),
                      if (wide)
                        const Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: _ColorSection()),
                            SizedBox(width: AppSpacing.l),
                            Expanded(child: _TypeSection()),
                          ],
                        )
                      else ...[
                        const _ColorSection(),
                        const SizedBox(height: AppSpacing.l),
                        const _TypeSection(),
                      ],
                      const SizedBox(height: AppSpacing.l),
                      if (wide)
                        const Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: _ShapeDepthSection()),
                            SizedBox(width: AppSpacing.l),
                            Expanded(child: _ComponentSection()),
                          ],
                        )
                      else ...[
                        const _ShapeDepthSection(),
                        const SizedBox(height: AppSpacing.l),
                        const _ComponentSection(),
                      ],
                      const SizedBox(height: AppSpacing.l),
                      const _MotionSection(
                        key: ValueKey('design_token_gallery_motion'),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _GalleryIntro extends StatelessWidget {
  const _GalleryIntro();

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Calm structure. Electric intent.',
          style: AppTypography.displaySerif.copyWith(
            color: context.chroma.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          'Semantic color, type, shape, depth, and motion primitives for '
          'the final Unbound interface.',
          style: Theme.of(
            context,
          ).textTheme.bodyMedium?.copyWith(color: context.chroma.textSecondary),
        ),
      ],
    );
  }
}

class _GalleryCard extends StatelessWidget {
  const _GalleryCard({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: chroma.surface,
        borderRadius: AppRadius.rL,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              title,
              style: AppTypography.sectionTitle.copyWith(
                color: chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            child,
          ],
        ),
      ),
    );
  }
}

class _ColorSection extends StatelessWidget {
  const _ColorSection();

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return _GalleryCard(
      title: 'Color roles',
      child: Wrap(
        spacing: AppSpacing.s,
        runSpacing: AppSpacing.s,
        children: [
          _Swatch('canvas', c.canvas, c.textPrimary),
          _Swatch('chrome', c.chrome, c.textPrimary),
          _Swatch('surface', c.surface, c.textPrimary),
          _Swatch('surface-raised', c.surfaceRaised, c.textPrimary),
          _Swatch('surface-interactive', c.surfaceInteractive, c.textPrimary),
          _Swatch('border-subtle', c.borderSubtle, c.textPrimary),
          _Swatch('border-strong', c.borderStrong, c.textPrimary),
          _Swatch('accent', c.accent, c.onAccent),
          _Swatch('accent-hover', c.accentHover, c.onAccent),
          _Swatch('accent-pressed', c.accentPressed, c.onAccent),
          _Swatch('on-accent', c.onAccent, c.accent),
          _Swatch('accent-container', c.accentContainer, c.accentInk),
          _Swatch(
            'accent-container-strong',
            c.accentContainerStrong,
            c.accentInk,
          ),
          _Swatch('accent-border', c.accentBorder, c.accentInk),
          _Swatch('accent-ink', c.accentInk, c.canvas),
          _Swatch('text-primary', c.textPrimary, c.canvas),
          _Swatch('text-secondary', c.textSecondary, c.canvas),
          _Swatch('text-tertiary', c.textTertiary, c.canvas),
          _Swatch('text-disabled', c.textDisabled, c.canvas),
          _Swatch('bubble-top', c.bubbleTop, c.textPrimary),
          _Swatch('bubble-bottom', c.bubbleBottom, c.textPrimary),
          _Swatch('provider-openai', c.pOpenAI, c.canvas),
          _Swatch('provider-google', c.pGoogle, c.canvas),
          _Swatch('provider-router', c.pRouter, c.canvas),
          _Swatch('provider-self', c.pSelf, c.canvas),
          _Swatch('cost-free', c.costFree, c.canvas),
          _Swatch('cost-budget', c.costBudget, c.canvas),
          _Swatch('cost-low', c.costLow, c.canvas),
          _Swatch('cost-mid', c.costMid, c.canvas),
          _Swatch('cost-high', c.costHigh, c.canvas),
          _Swatch('cost-premium', c.costPremium, c.canvas),
          _Swatch('cost-unknown', c.costUnknown, c.canvas),
          _Swatch('success-container', c.successContainer, c.success),
          _Swatch('warning-container', c.warningContainer, c.warning),
          _Swatch('danger-container', c.dangerContainer, c.danger),
        ],
      ),
    );
  }
}

class _Swatch extends StatefulWidget {
  const _Swatch(this.name, this.background, this.foreground);

  final String name;
  final Color background;
  final Color foreground;

  @override
  State<_Swatch> createState() => _SwatchState();
}

class _SwatchState extends State<_Swatch> {
  Timer? _reset;
  bool _copied = false;

  @override
  void dispose() {
    _reset?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final resolvedBackground = widget.background.a < 1
        ? Color.alphaBlend(widget.background, context.chroma.surface)
        : widget.background;
    final ratio = AppChroma.contrastRatio(
      widget.foreground,
      resolvedBackground,
    );
    return InkWell(
      onTap: () async {
        final l10n = AppLocalizations.of(context)!;
        try {
          await Clipboard.setData(
            ClipboardData(text: 'var(--ub-${widget.name})'),
          );
          if (!context.mounted) return;
          setState(() => _copied = true);
          _reset?.cancel();
          _reset = Timer(AppMotionFx.copyRevert, () {
            if (mounted) setState(() => _copied = false);
          });
          PixelFx.burstAt(context, target: context, spec: PixelBurst.copy);
          AppFeedback.success(context, l10n.copiedToClipboard);
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.uiActionFailed,
            fields: {'action': LogValue.token('token_copy')},
            error: error,
            stackTrace: stackTrace,
          );
          if (context.mounted) AppFeedback.error(context, l10n.failed);
        }
      },
      borderRadius: AppRadius.rS,
      child: Container(
        width: 150,
        constraints: const BoxConstraints(minHeight: 76),
        padding: const EdgeInsets.all(AppSpacing.s),
        decoration: BoxDecoration(
          color: widget.background,
          borderRadius: AppRadius.rS,
          border: Border.all(color: context.chroma.borderSubtle),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            Text(
              _copied ? '✓ ${widget.name}' : widget.name,
              style: AppTypography.compactLabel.copyWith(
                color: widget.foreground,
              ),
            ),
            Text(
              '${ratio.toStringAsFixed(1)}:1',
              style: AppTypography.badge.copyWith(color: widget.foreground),
            ),
          ],
        ),
      ),
    );
  }
}

class _TypeSection extends StatelessWidget {
  const _TypeSection();

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return _GalleryCard(
      title: 'Typography',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Editorial hero',
            style: AppTypography.displaySerif.copyWith(color: c.textPrimary),
          ),
          const SizedBox(height: AppSpacing.m),
          const _TypeSample('screenTitle', AppTypography.screenTitle),
          const _TypeSample('sectionTitle', AppTypography.sectionTitle),
          const _TypeSample('controlLabel', AppTypography.controlLabel),
          const _TypeSample('controlValue', AppTypography.controlValue),
          const _TypeSample('supporting', AppTypography.supporting),
          const _TypeSample('compactLabel', AppTypography.compactLabel),
          const _TypeSample('badge', AppTypography.badge),
        ],
      ),
    );
  }
}

class _TypeSample extends StatelessWidget {
  const _TypeSample(this.name, this.style);

  final String name;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      child: Text(
        '$name · The quick brown fox',
        style: style.copyWith(color: context.chroma.textPrimary),
      ),
    );
  }
}

class _ShapeDepthSection extends StatelessWidget {
  const _ShapeDepthSection();

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final samples = <(String, BorderRadius, List<BoxShadow>)>[
      ('xs · 4', AppRadius.rXS, const []),
      ('s · 8', AppRadius.rS, const []),
      ('m · 14', AppRadius.rM, AppElevation.ambient(c)),
      ('l · 20', AppRadius.rL, AppElevation.floatingShadow(c)),
      ('pill', AppRadius.rPill, AppElevation.accentGlow(c)),
    ];
    return _GalleryCard(
      title: 'Shape & depth',
      child: Wrap(
        spacing: AppSpacing.m,
        runSpacing: AppSpacing.m,
        children: [
          for (final sample in samples)
            Container(
              width: 112,
              height: 64,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: c.surfaceRaised,
                borderRadius: sample.$2,
                border: Border.all(color: c.borderStrong),
                boxShadow: sample.$3,
              ),
              child: Text(
                sample.$1,
                style: AppTypography.compactLabel.copyWith(
                  color: c.textSecondary,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ComponentSection extends StatelessWidget {
  const _ComponentSection();

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return _GalleryCard(
      title: 'New surface archetypes',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'persona', label: Text('Personas')),
              ButtonSegment(value: 'skills', label: Text('Skills')),
              ButtonSegment(value: 'memory', label: Text('Memories')),
            ],
            selected: const {'persona'},
            showSelectedIcon: false,
            onSelectionChanged: (_) {},
          ),
          const SizedBox(height: AppSpacing.l),
          Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.m,
              vertical: AppSpacing.s,
            ),
            decoration: BoxDecoration(
              color: c.accentContainer,
              borderRadius: AppRadius.rPill,
              border: Border.all(color: c.accentBorder),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.tune_rounded, size: 14, color: c.accentInk),
                const SizedBox(width: AppSpacing.s),
                Flexible(
                  child: Text(
                    'Claude · Researcher',
                    style: AppTypography.compactLabel.copyWith(
                      color: c.accentInk,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          const _ModeSpecRow(
            icon: Icons.chat_bubble_outline_rounded,
            label: 'Chat',
            selected: false,
          ),
          const _ModeSpecRow(
            icon: Icons.auto_awesome_rounded,
            label: 'Agent',
            selected: true,
          ),
        ],
      ),
    );
  }
}

class _ModeSpecRow extends StatelessWidget {
  const _ModeSpecRow({
    required this.icon,
    required this.label,
    required this.selected,
  });

  final IconData icon;
  final String label;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final ink = selected ? c.accentInk : c.textPrimary;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.m,
      ),
      decoration: BoxDecoration(
        color: selected ? c.accentContainer : Colors.transparent,
        border: Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 20, color: ink),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Text(
              label,
              style: AppTypography.controlLabel.copyWith(color: ink),
            ),
          ),
          if (selected) Icon(Icons.check_rounded, size: 18, color: ink),
        ],
      ),
    );
  }
}

class _MotionSection extends StatelessWidget {
  const _MotionSection({super.key});

  @override
  Widget build(BuildContext context) {
    return const _GalleryCard(
      title: 'Motion',
      child: Column(
        children: [
          _MotionChip('instant', AppMotion.instant),
          _MotionChip('fast', AppMotion.fast),
          _MotionChip('standard', AppMotion.standard),
          _MotionChip('slow', AppMotion.slow),
          _MotionChip('deliberate', AppMotion.deliberate),
        ],
      ),
    );
  }
}

class _MotionChip extends StatefulWidget {
  const _MotionChip(this.name, this.duration);

  final String name;
  final Duration duration;

  @override
  State<_MotionChip> createState() => _MotionChipState();
}

class _MotionChipState extends State<_MotionChip> {
  bool _played = false;

  void _play() {
    setState(() => _played = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _played = true);
    });
  }

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: _play,
      child: Padding(
        padding: const EdgeInsetsDirectional.symmetric(vertical: 6),
        child: Row(
          children: [
            SizedBox(
              width: 130,
              child: Text(
                '${widget.name} · ${widget.duration.inMilliseconds}ms',
                style: AppTypography.compactLabel.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
            Expanded(
              child: TweenAnimationBuilder<double>(
                tween: Tween(end: _played ? 1 : 0),
                duration: AppMotion.accessible(
                  context,
                  _played ? widget.duration : Duration.zero,
                ),
                curve: AppMotion.easeOut,
                builder: (context, position, _) => Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: FractionallySizedBox(
                    widthFactor: position.clamp(.01, 1),
                    alignment: AlignmentDirectional.centerStart,
                    child: Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: context.chroma.accent,
                          borderRadius: AppRadius.rXS,
                        ),
                        child: const SizedBox.square(dimension: 8),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
