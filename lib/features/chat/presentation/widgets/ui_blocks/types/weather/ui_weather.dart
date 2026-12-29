// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../../../../../domain/ui_blocks/types/weather/weather.dart';
import '../../ui_block_render_args.dart';
import '../../ui_block_shell.dart';

/// Fixed vocabulary and bundled Lucide icons, never model-provided emoji.
IconData weatherIcon(UiWeatherCondition condition) => switch (condition) {
  UiWeatherCondition.clear => LucideIcons.sun,
  UiWeatherCondition.partly => LucideIcons.cloudSun,
  UiWeatherCondition.cloudy => LucideIcons.cloud,
  UiWeatherCondition.rain => LucideIcons.cloudRain,
  UiWeatherCondition.showers => LucideIcons.cloudDrizzle,
  UiWeatherCondition.storm => LucideIcons.cloudLightning,
  UiWeatherCondition.snow => LucideIcons.snowflake,
  UiWeatherCondition.fog => LucideIcons.cloudFog,
  UiWeatherCondition.wind => LucideIcons.wind,
  UiWeatherCondition.nightClear => LucideIcons.moon,
  UiWeatherCondition.nightCloudy => LucideIcons.cloudMoon,
};

String weatherLabel(AppLocalizations l, UiWeatherCondition condition) =>
    switch (condition) {
      UiWeatherCondition.clear => l.travelClear,
      UiWeatherCondition.partly => l.travelPartly,
      UiWeatherCondition.cloudy => l.travelCloudy,
      UiWeatherCondition.rain => l.travelRain,
      UiWeatherCondition.showers => l.travelShowers,
      UiWeatherCondition.storm => l.travelStorm,
      UiWeatherCondition.snow => l.travelSnow,
      UiWeatherCondition.fog => l.travelFog,
      UiWeatherCondition.wind => l.travelWind,
      UiWeatherCondition.nightClear => l.travelNightClear,
      UiWeatherCondition.nightCloudy => l.travelNightCloudy,
    };

/// A sourced forecast with serif temperature and weekly range bars.
class UiWeather extends StatelessWidget {
  const UiWeather({super.key, required this.block});
  final UiWeatherBlock block;
  String _temp(double value) => '${weatherNumber(value)}°';
  Widget _condition(AppLocalizations l, UiWeatherCondition condition) =>
      Tooltip(
        message: weatherLabel(l, condition),
        child: Icon(
          weatherIcon(condition),
          size: 20,
          semanticLabel: weatherLabel(l, condition),
        ),
      );
  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return UiBlockShell(
      title: block.title ?? block.location,
      kicker: block.source,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Flexible(
                child: Text(
                  '${_temp(block.now.temp)}${block.unit}',
                  style: AppTypography.proPriceSerif.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (block.title != null)
                      Text(block.location, style: AppTypography.rowTitle),
                    Wrap(
                      spacing: AppSpacing.s,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        _condition(l, block.now.condition),
                        Text(
                          weatherLabel(l, block.now.condition),
                          style: AppTypography.supporting,
                        ),
                      ],
                    ),
                    if (block.now.wind != null)
                      Text(
                        '${l.travelWindSpeed}: ${block.now.wind}',
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textSecondary,
                        ),
                      ),
                    if (block.now.feels != null)
                      Text(
                        l.travelFeels(
                          '${_temp(block.now.feels!)}${block.unit}',
                        ),
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textSecondary,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (block.hourly.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.m),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final hour in block.hourly)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(
                          end: AppSpacing.s,
                        ),
                        child: Container(
                          constraints: const BoxConstraints(minWidth: 46),
                          padding: const EdgeInsets.symmetric(
                            vertical: AppSpacing.s,
                            horizontal: AppSpacing.s,
                          ),
                          decoration: BoxDecoration(
                            color: context.chroma.canvas,
                            border: Border.all(
                              color: context.chroma.borderSubtle,
                            ),
                            borderRadius: AppRadius.rM,
                          ),
                          child: Column(
                            children: [
                              Text(
                                hour.time,
                                style: AppTypography.mono.copyWith(
                                  color: context.chroma.textSecondary,
                                ),
                              ),
                              const SizedBox(height: AppSpacing.xs),
                              _condition(l, hour.condition),
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                _temp(hour.temp),
                                style: AppTypography.controlLabel,
                              ),
                              if (hour.precip != null)
                                Text(
                                  '${weatherNumber(hour.precip!)}%',
                                  style: AppTypography.mono.copyWith(
                                    color: context.chroma.textSecondary,
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          for (final day in block.daily)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
              child: Semantics(
                label:
                    '${day.day}, ${weatherLabel(l, day.condition)}, '
                    '${_temp(day.min)}${block.unit} – ${_temp(day.max)}${block.unit}'
                    '${day.precip == null ? '' : ', ${weatherNumber(day.precip!)}%'}',
                excludeSemantics: true,
                child: Row(
                  children: [
                    Expanded(
                      flex: 2,
                      child: Text(day.day, style: AppTypography.supporting),
                    ),
                    _condition(l, day.condition),
                    const SizedBox(width: AppSpacing.s),
                    Flexible(
                      child: Text(
                        _temp(day.min),
                        style: AppTypography.mono.copyWith(
                          color: context.chroma.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      flex: 3,
                      child: LayoutBuilder(
                        builder: (context, constraints) {
                          final range = block.dayRange(day);
                          return Container(
                            height: 6,
                            decoration: BoxDecoration(
                              color: context.chroma.canvas,
                              borderRadius: AppRadius.rXS,
                            ),
                            child: Stack(
                              children: [
                                PositionedDirectional(
                                  start: constraints.maxWidth * range.start,
                                  width: (constraints.maxWidth * range.width)
                                      .clamp(2, constraints.maxWidth),
                                  top: 0,
                                  bottom: 0,
                                  child: DecoratedBox(
                                    decoration: BoxDecoration(
                                      borderRadius: AppRadius.rXS,
                                      gradient: LinearGradient(
                                        colors: [
                                          context.chroma.success,
                                          context.chroma.warning,
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Flexible(
                      child: Text(_temp(day.max), style: AppTypography.mono),
                    ),
                    if (day.precip != null) ...[
                      const SizedBox(width: AppSpacing.s),
                      Flexible(
                        child: Text(
                          '${weatherNumber(day.precip!)}%',
                          style: AppTypography.mono.copyWith(
                            color: context.chroma.textSecondary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

Widget buildUiBlock(UiBlockRenderArgs args) =>
    UiWeather(block: args.block as UiWeatherBlock);
