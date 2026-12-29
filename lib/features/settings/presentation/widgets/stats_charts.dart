// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Locale-aware formats shared by the statistics cards, rows and charts.
abstract final class StatsNumberFormat {
  static String count(BuildContext context, num value) =>
      NumberFormat.decimalPattern(
        Localizations.localeOf(context).toString(),
      ).format(value.round());

  static String tokens(BuildContext context, num value) =>
      (NumberFormat.compact(
        locale: Localizations.localeOf(context).toString(),
      )..maximumFractionDigits = 1).format(value.round());

  /// OpenRouter bills in USD. Tiny spend stays visible instead of reading zero.
  static String money(BuildContext context, num value, {bool balance = false}) {
    final format = NumberFormat.currency(
      locale: Localizations.localeOf(context).toString(),
      name: 'USD',
      symbol: r'$',
      decimalDigits: 2,
    );
    final amount = format.format(value);
    if (!balance && value > 0 && amount == format.format(0)) {
      return '<${format.format(0.01)}';
    }
    return amount;
  }
}

/// A value that rises from zero when new statistics arrive.
class CountUpStatNumber extends StatelessWidget {
  const CountUpStatNumber({
    required this.value,
    this.tokens = false,
    super.key,
  });

  final int value;
  final bool tokens;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    key: ValueKey(value),
    tween: Tween(begin: 0, end: value.toDouble()),
    duration: AppMotion.accessible(context, AppMotionFx.countUp),
    curve: AppMotion.easeCountUp,
    builder: (context, current, _) => Text(
      tokens
          ? StatsNumberFormat.tokens(context, current)
          : StatsNumberFormat.count(context, current),
      style: AppTypography.statNumber.copyWith(
        color: context.chroma.textPrimary,
      ),
    ),
  );
}

/// Seven days of activity built from square cells, with the newest day marked.
class PixelActivityChart extends StatefulWidget {
  const PixelActivityChart({required this.data, this.today, super.key});

  final Map<DateTime, int> data;
  final DateTime? today;

  @visibleForTesting
  static int cellCount(int value, int maximum) =>
      maximum <= 0 ? 0 : ((value / maximum) * 14).round().clamp(0, 14);

  @override
  State<PixelActivityChart> createState() => _PixelActivityChartState();
}

class _PixelActivityChartState extends State<PixelActivityChart>
    with SingleTickerProviderStateMixin {
  late final AnimationController _arrival = AnimationController(
    vsync: this,
    duration:
        AppMotionFx.chartCell +
        AppMotionFx.chartColStagger * 6 +
        AppMotionFx.chartRowStagger * 13,
  );
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _arrival.value = 1;
    } else if (!_started) {
      _arrival.forward();
    }
    _started = true;
  }

  @override
  void didUpdateWidget(PixelActivityChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) {
      if (AppMotion.reduce(context)) {
        _arrival.value = 1;
      } else {
        _arrival.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _arrival.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final locale = Localizations.localeOf(context).toString();
    final entries = widget.data.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    final max = entries.fold<int>(
      0,
      (current, entry) => entry.value > current ? entry.value : current,
    );
    final today = widget.today ?? DateTime.now();
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: c.borderSubtle),
      ),
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(12, 16, 12, 12),
        child: AnimatedBuilder(
          animation: _arrival,
          builder: (context, _) => Row(
            children: [
              for (var col = 0; col < entries.length; col++) ...[
                Expanded(
                  child: Semantics(
                    label:
                        '${DateFormat.EEEE(locale).format(entries[col].key)}, '
                        '${StatsNumberFormat.count(context, entries[col].value)}',
                    child: Column(
                      children: [
                        for (var row = 13; row >= 0; row--) ...[
                          if (row < 13) const SizedBox(height: 3),
                          ExcludeSemantics(
                            child: _Cell(
                              key: ValueKey('chart_cell_${col}_$row'),
                              lit:
                                  row <
                                  PixelActivityChart.cellCount(
                                    entries[col].value,
                                    max,
                                  ),
                              today:
                                  entries[col].key.year == today.year &&
                                  entries[col].key.month == today.month &&
                                  entries[col].key.day == today.day,
                              progress: _cellProgress(col, row),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        ExcludeSemantics(
                          child: Text(
                            DateFormat.EEEEE(locale).format(entries[col].key),
                            style: AppTypography.metaMono.copyWith(
                              color:
                                  entries[col].key.year == today.year &&
                                      entries[col].key.month == today.month &&
                                      entries[col].key.day == today.day
                                  ? c.accentInk
                                  : c.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (col < entries.length - 1) const SizedBox(width: 6),
              ],
            ],
          ),
        ),
      ),
    );
  }

  double _cellProgress(int col, int row) {
    final elapsed = _arrival.value * _arrival.duration!.inMilliseconds;
    final delay =
        col * AppMotionFx.chartColStagger.inMilliseconds +
        row * AppMotionFx.chartRowStagger.inMilliseconds;
    final phase = ((elapsed - delay) / AppMotionFx.chartCell.inMilliseconds)
        .clamp(0.0, 1.0);
    return AppMotion.easeSpring.transform(phase);
  }
}

class _Cell extends StatelessWidget {
  const _Cell({
    super.key,
    required this.lit,
    required this.today,
    required this.progress,
  });

  final bool lit;
  final bool today;
  final double progress;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Transform.translate(
      offset: Offset(0, lit ? -14 * (1 - progress) : 0),
      child: Transform.scale(
        scale: lit ? .6 + .4 * progress : 1,
        child: Opacity(
          opacity: lit ? progress.clamp(0.0, 1.0) : 1,
          child: Container(
            width: 26,
            height: 8,
            constraints: const BoxConstraints(maxWidth: 26),
            decoration: BoxDecoration(
              color: lit
                  ? (today ? c.accent : c.accentContainerStrong)
                  : Colors.transparent,
              borderRadius: AppRadius.rXS,
              boxShadow: lit && today
                  ? [BoxShadow(color: c.accentGlow, blurRadius: 12)]
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

String providerDisplayName(String provider) {
  if (provider.isEmpty) return provider;
  const names = {
    'openai': 'OpenAI',
    'openrouter': 'OpenRouter',
    'anthropic': 'Anthropic',
    'google': 'Google',
    'self-hosted': 'Self-hosted',
    'meta-llama': 'Meta Llama',
    'mistralai': 'Mistral AI',
    'deepseek': 'DeepSeek',
    'qwen': 'Qwen',
    'cohere': 'Cohere',
    'perplexity': 'Perplexity',
    'other': 'Other',
  };
  return names[provider.toLowerCase()] ??
      provider[0].toUpperCase() + provider.substring(1);
}

/// A proportional provider strip with a readable legend below it.
class ProviderUsageBar extends StatefulWidget {
  const ProviderUsageBar({required this.tokens, super.key});

  final Map<String, int> tokens;

  @override
  State<ProviderUsageBar> createState() => _ProviderUsageBarState();
}

class _ProviderUsageBarState extends State<ProviderUsageBar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _arrival = AnimationController(
    vsync: this,
    duration: AppMotionFx.providerBar + AppMotionFx.providerBarStagger * 6,
  );
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _arrival.value = 1;
    } else if (!_started) {
      _arrival.forward();
    }
    _started = true;
  }

  @override
  void didUpdateWidget(ProviderUsageBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tokens != widget.tokens) {
      if (AppMotion.reduce(context)) {
        _arrival.value = 1;
      } else {
        _arrival.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _arrival.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final entries =
        widget.tokens.entries.where((entry) => entry.value > 0).toList()
          ..sort((a, b) => b.value.compareTo(a.value));
    final total = entries.fold<int>(0, (sum, entry) => sum + entry.value);
    if (total == 0) return const SizedBox.shrink();
    Color colorFor(int i) => switch (entries[i].key.toLowerCase()) {
      'openai' => c.pOpenAI,
      'google' => c.pGoogle,
      'openrouter' => c.pRouter,
      'self-hosted' => c.pSelf,
      _ => [c.accent, c.success, c.accentHover, c.warning][i % 4],
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: c.borderSubtle),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: 12,
              child: AnimatedBuilder(
                animation: _arrival,
                builder: (context, _) => Row(
                  children: [
                    for (var i = 0; i < entries.length; i++) ...[
                      if (i > 0) const SizedBox(width: 2),
                      Expanded(
                        flex: entries[i].value,
                        child: Transform.scale(
                          alignment: AlignmentDirectional.centerStart,
                          scaleX: AppMotion.easeOut.transform(
                            ((_arrival.value *
                                            _arrival.duration!.inMilliseconds -
                                        i *
                                            AppMotionFx
                                                .providerBarStagger
                                                .inMilliseconds) /
                                    AppMotionFx.providerBar.inMilliseconds)
                                .clamp(0.0, 1.0),
                          ),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colorFor(i),
                              borderRadius: AppRadius.rXS,
                            ),
                            child: const SizedBox(height: 12),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                for (var i = 0; i < entries.length; i++)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: colorFor(i),
                          borderRadius: AppRadius.rXS,
                        ),
                        child: const SizedBox.square(dimension: 8),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '${providerDisplayName(entries[i].key)} '
                        '${(entries[i].value / total * 100).round()}%',
                        style: AppTypography.supporting.copyWith(
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
