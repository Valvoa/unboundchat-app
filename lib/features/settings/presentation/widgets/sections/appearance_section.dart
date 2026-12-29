// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/accent_presets.dart';
import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/audio_cue_provider.dart';
import '../../../../../core/config/interaction_budgets.dart';
import '../../../../../core/config/locale_provider.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/open_rail_tokens.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/theme_provider.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/widgets/open_rail/kit/radio_card.dart';
import '../../../../../shared/widgets/open_rail/theme_reveal.dart';
import '../../../data/providers/settings_service_providers.dart';
import '../settings_card.dart';
import '../settings_row.dart';
import '../settings_toggle_row.dart';

/// Test seam for the full-screen reveal; production always uses ThemeReveal.
@visibleForTesting
Future<void> Function(BuildContext, Offset, Future<void> Function())?
appearanceRevealOverride;

Future<void> _revealAppearance(
  BuildContext context,
  Offset position,
  Future<void> Function() apply,
) =>
    appearanceRevealOverride?.call(context, position, apply) ??
    ThemeReveal.run(context, tapGlobal: position, apply: apply);

Future<void> _showAppearancePicker(
  BuildContext context,
  Widget Function(VoidCallback dismiss) builder,
) {
  // All selections from this picker share a claim, including callbacks that
  // finish while its pop transition still leaves the route mounted.
  var dismissed = false;
  return showAppSheet<void>(
    context: context,
    builder: (sheetContext) {
      final route = ModalRoute.of(sheetContext);
      return builder(() {
        if (dismissed || route == null || !route.isCurrent) return;
        dismissed = true;
        route.navigator?.pop();
      });
    },
  );
}

/// Mobile-shell wrapper for the "Appearance" section: theme mode, accent
/// color, sound effects, language, and (desktop only) minimize-to-tray.
class AppearanceSection extends StatelessWidget {
  const AppearanceSection({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.appearance),
        SettingsCard(children: appearanceSectionTiles()),
      ],
    );
  }
}

/// Tile list for the Appearance section. The system-tray row is gated by
/// the desktop-platform check, matching the original mobile-shell logic.
List<Widget> appearanceSectionTiles() {
  return [
    const _ThemeModeTile(),
    const _AccentColorTile(),
    const _SoundEffectsTile(),
    const _LanguageSettingsTile(),
    if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
      const _SystemTrayTile(),
  ];
}

class _ThemeModeTile extends ConsumerWidget {
  const _ThemeModeTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(themeSettingsProvider);
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.brightness,
      title: l10n.themeMode,
      subtitle: switch (settings.mode) {
        AppThemeMode.system => l10n.system,
        AppThemeMode.light => l10n.themeModeLight,
        AppThemeMode.dark => l10n.themeModeDark,
      },
      onTap: () => _showAppearancePicker(
        context,
        (dismiss) => _ThemeChoiceSheet(settings: settings, onSelected: dismiss),
      ),
    );
  }
}

class _ThemeChoiceSheet extends ConsumerWidget {
  const _ThemeChoiceSheet({required this.settings, required this.onSelected});

  final ThemeSettings settings;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final seed = settings.seedColor ?? AccentPresets.defaultSeed;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.themeMode,
              style: AppTypography.sheetTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xl),
            LayoutBuilder(
              builder: (context, constraints) {
                final cardWidth = (constraints.maxWidth - 20) / 3;
                return Row(
                  spacing: 10,
                  children: [
                    for (final mode in const [
                      AppThemeMode.system,
                      AppThemeMode.light,
                      AppThemeMode.dark,
                    ])
                      SizedBox(
                        width: cardWidth,
                        child: _ThemePreviewCard(
                          label: switch (mode) {
                            AppThemeMode.system => l10n.system,
                            AppThemeMode.light => l10n.themeModeLight,
                            AppThemeMode.dark => l10n.themeModeDark,
                          },
                          mode: mode,
                          seed: seed,
                          selected: mode == settings.mode,
                          onTap: (position) async {
                            Future<void> apply() => ref
                                .read(themeSettingsProvider.notifier)
                                .setThemeMode(mode);
                            final platformBrightness =
                                MediaQuery.platformBrightnessOf(context);
                            if (settings.resolveBrightness(
                                  platformBrightness,
                                ) ==
                                settings
                                    .copyWith(mode: mode)
                                    .resolveBrightness(platformBrightness)) {
                              await apply();
                            } else {
                              await _revealAppearance(context, position, apply);
                            }
                            onSelected();
                          },
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _ThemePreviewCard extends StatelessWidget {
  const _ThemePreviewCard({
    required this.label,
    required this.mode,
    required this.seed,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final AppThemeMode mode;
  final Color seed;
  final bool selected;
  final ValueChanged<Offset> onTap;

  @override
  Widget build(BuildContext context) {
    final chroma = AppChroma.from(
      brightness: mode == AppThemeMode.dark
          ? Brightness.dark
          : Brightness.light,
      seed: seed,
    );
    final radius = BorderRadius.circular(AppRadius.button);
    final border = Border.all(
      color: selected ? context.chroma.accent : context.chroma.borderStrong,
      width: selected ? 2 : 1,
    );
    Offset? position;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      child: InkWell(
        onTapDown: (details) => position = details.globalPosition,
        onTap: () {
          final box = context.findRenderObject() as RenderBox;
          onTap(position ?? box.localToGlobal(box.size.center(Offset.zero)));
        },
        borderRadius: AppRadius.rM,
        child: Column(
          children: [
            AspectRatio(
              aspectRatio: 3 / 4,
              child: Container(
                padding: mode == AppThemeMode.system
                    ? EdgeInsets.zero
                    : const EdgeInsets.all(AppSpacing.s),
                decoration: BoxDecoration(
                  color: chroma.canvas,
                  borderRadius: radius,
                  border: mode == AppThemeMode.system ? null : border,
                ),
                foregroundDecoration: mode == AppThemeMode.system
                    ? BoxDecoration(borderRadius: radius, border: border)
                    : null,
                child: mode == AppThemeMode.system
                    ? ClipRRect(
                        borderRadius: radius,
                        child: CustomPaint(
                          painter: _SystemSplitPainter(
                            dark: AppChroma.from(
                              brightness: Brightness.dark,
                              seed: seed,
                            ).canvas,
                            rtl:
                                Directionality.of(context) == TextDirection.rtl,
                          ),
                          child: const SizedBox.expand(),
                        ),
                      )
                    : _ThemePreviewScene(chroma: chroma),
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.controlValue.copyWith(
                color: selected
                    ? context.chroma.accentInk
                    : context.chroma.textSecondary,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SystemSplitPainter extends CustomPainter {
  const _SystemSplitPainter({required this.dark, required this.rtl});

  final Color dark;
  final bool rtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (rtl) {
      canvas.save();
      canvas.translate(size.width, 0);
      canvas.scale(-1, 1);
    }
    final halfSum = (size.width + size.height) / 2;
    final darkHalf = Path()
      ..moveTo(halfSum, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..lineTo(halfSum - size.height, size.height)
      ..close();
    canvas.drawPath(darkHalf, Paint()..color = dark);
    if (rtl) canvas.restore();
  }

  @override
  bool shouldRepaint(_SystemSplitPainter old) =>
      old.dark != dark || old.rtl != rtl;
}

class _ThemePreviewScene extends StatelessWidget {
  const _ThemePreviewScene({required this.chroma});

  final AppChroma chroma;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _PreviewBar(
        widthFactor: .6,
        color: chroma.textPrimary.withValues(alpha: .5),
      ),
      const SizedBox(height: 5),
      _PreviewBar(
        widthFactor: .8,
        color: chroma.textPrimary.withValues(alpha: .25),
      ),
      const Spacer(),
      Align(
        alignment: AlignmentDirectional.bottomEnd,
        child: Container(
          width: 48,
          height: 14,
          decoration: BoxDecoration(
            color: chroma.accent,
            borderRadius: const BorderRadiusDirectional.only(
              topStart: Radius.circular(AppRadius.s),
              topEnd: Radius.circular(AppRadius.s),
              bottomEnd: Radius.circular(AppPixel.radiusPin),
              bottomStart: Radius.circular(AppRadius.s),
            ),
          ),
        ),
      ),
    ],
  );
}

class _PreviewBar extends StatelessWidget {
  const _PreviewBar({required this.widthFactor, required this.color});
  final double widthFactor;
  final Color color;

  @override
  Widget build(BuildContext context) => FractionallySizedBox(
    widthFactor: widthFactor,
    alignment: AlignmentDirectional.centerStart,
    child: Container(
      height: 8,
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(AppPixel.radiusPin),
      ),
    ),
  );
}

class _AccentColorTile extends ConsumerWidget {
  const _AccentColorTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(themeSettingsProvider);
    final l10n = AppLocalizations.of(context)!;
    final color = settings.seedColor ?? context.chroma.accent;
    return SettingsRow(
      icon: AppIcons.paletteOutlined,
      title: l10n.accentColor,
      subtitle: settings.seedColor != null ? l10n.custom : l10n.defaultAccent,
      trailing: Container(
        width: 14,
        height: 14,
        decoration: BoxDecoration(color: color, borderRadius: AppRadius.rXS),
      ),
      onTap: () => _showAppearancePicker(
        context,
        (dismiss) =>
            _AccentChoiceSheet(settings: settings, onSelected: dismiss),
      ),
    );
  }
}

class _AccentChoiceSheet extends ConsumerWidget {
  const _AccentChoiceSheet({required this.settings, required this.onSelected});
  final ThemeSettings settings;
  final VoidCallback onSelected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.accentColor,
              style: AppTypography.sheetTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            GridView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 4,
                childAspectRatio: .82,
                crossAxisSpacing: 14,
                mainAxisSpacing: 14,
              ),
              itemCount: ThemeColors.presets.length,
              itemBuilder: (context, index) {
                final preset = ThemeColors.presets[index];
                final selected =
                    (settings.seedColor ?? AccentPresets.defaultSeed) ==
                    preset.color;
                return _AccentSwatch(
                  label: index == 0 ? l10n.defaultAccent : preset.name,
                  color: preset.color,
                  selected: selected,
                  onTap: (position) async {
                    await _revealAppearance(
                      context,
                      position,
                      () => ref
                          .read(themeSettingsProvider.notifier)
                          .setSeedColor(index == 0 ? null : preset.color),
                    );
                    onSelected();
                  },
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _AccentSwatch extends StatefulWidget {
  const _AccentSwatch({
    required this.label,
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final Color color;
  final bool selected;
  final ValueChanged<Offset> onTap;

  @override
  State<_AccentSwatch> createState() => _AccentSwatchState();
}

class _AccentSwatchState extends State<_AccentSwatch> {
  bool _hovered = false;
  Offset? _position;

  void _activate() {
    final box = context.findRenderObject() as RenderBox;
    widget.onTap(_position ?? box.localToGlobal(box.size.center(Offset.zero)));
    _position = null;
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: widget.label,
      inMutuallyExclusiveGroup: true,
      checked: widget.selected,
      excludeSemantics: true,
      onTap: _activate,
      child: InkWell(
        onHover: (hovered) => setState(() => _hovered = hovered),
        onTapDown: (details) => _position = details.globalPosition,
        onTap: _activate,
        borderRadius: AppRadius.rM,
        child: Column(
          children: [
            SizedBox(
              height: 64,
              child: Center(
                child: AnimatedScale(
                  scale: _hovered ? 1.08 : 1,
                  duration: AppMotion.accessible(context, AppMotion.med),
                  curve: AppMotion.easeSpring,
                  child: Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: widget.color,
                      shape: BoxShape.circle,
                      boxShadow: widget.selected
                          ? [
                              BoxShadow(color: widget.color, spreadRadius: 5),
                              BoxShadow(
                                color: context.chroma.surface,
                                spreadRadius: 3,
                              ),
                            ]
                          : null,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.supporting.copyWith(
                color: widget.selected
                    ? context.chroma.textPrimary
                    : context.chroma.textSecondary,
                fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w400,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SoundEffectsTile extends ConsumerWidget {
  const _SoundEffectsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final enabled = ref.watch(audioCueEnabledProvider);
    return SettingsToggleRow(
      icon: enabled ? AppIcons.volumeUp : AppIcons.volumeOff,
      title: l10n.soundEffects,
      subtitle: l10n.soundEffectsDescription,
      value: enabled,
      onChanged: (_) {
        ref.read(audioCueEnabledProvider.notifier).toggle();
      },
    );
  }
}

class _LanguageSettingsTile extends ConsumerWidget {
  const _LanguageSettingsTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final currentLocale = ref.watch(localeProvider);
    final l10n = AppLocalizations.of(context)!;
    final isSystem = currentLocale == null;
    final displayName = isSystem
        ? l10n.systemDefault
        : AppLocales.getDisplayName(currentLocale);
    final flag = isSystem ? '🌐' : AppLocales.getFlag(currentLocale);

    return SettingsRow(
      icon: AppIcons.language,
      title: l10n.language,
      subtitle: displayName,
      trailing: Text(flag, style: AppTypography.screenTitle),
      onTap: () => _show(context, ref, currentLocale),
    );
  }

  void _show(BuildContext context, WidgetRef ref, Locale? currentLocale) {
    final l10n = AppLocalizations.of(context)!;
    showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(sheetContext).height * .6,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Text(
                  l10n.selectLanguage,
                  style: AppTypography.sheetTitle.copyWith(
                    color: sheetContext.chroma.textPrimary,
                  ),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
                  children: [
                    RadioCard<Locale?>(
                      value: null,
                      groupValue: currentLocale,
                      title: l10n.systemDefault,
                      onChanged: (_) {
                        ref.read(localeProvider.notifier).setLocale(null);
                        Navigator.pop(sheetContext);
                      },
                    ),
                    const SizedBox(height: AppSpacing.s),
                    for (final locale in AppLocales.supportedLocales) ...[
                      RadioCard<Locale?>(
                        value: locale,
                        groupValue: currentLocale,
                        title: AppLocales.getDisplayName(locale),
                        subtitle:
                            '${AppLocales.getEnglishName(locale)}'
                            '${AppLocales.isRtl(locale) ? ' · ${l10n.languageRightToLeft}' : ''}',
                        onChanged: (value) {
                          ref.read(localeProvider.notifier).setLocale(value);
                          Navigator.pop(sheetContext);
                        },
                      ),
                      const SizedBox(height: AppSpacing.s),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SystemTrayTile extends ConsumerStatefulWidget {
  const _SystemTrayTile();

  @override
  ConsumerState<_SystemTrayTile> createState() => _SystemTrayTileState();
}

class _SystemTrayTileState extends ConsumerState<_SystemTrayTile> {
  bool _minimizeToTray = false;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _minimizeToTray = ref.read(systemTrayServiceProvider).minimizeToTray;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return SettingsToggleRow(
      icon: AppIcons.minimize,
      title: l10n.minimizeToTray,
      subtitle: l10n.minimizeToTrayDescription,
      value: _minimizeToTray,
      onChanged: _saving
          ? null
          : (value) async {
              if (_saving) return;
              await ref.read(audioCueServiceProvider).playToggle();
              if (!context.mounted) return;
              final saved = await runGuardedAction<bool>(
                context,
                event: LogEvents.settingsMinimizeToTrayFailed,
                within: InteractionBudgets.storage,
                setBusy: (busy) => setState(() => _saving = busy),
                failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
                action: () async {
                  await ref
                      .read(systemTrayServiceProvider)
                      .setMinimizeToTray(value);
                  return true;
                },
              );
              if (saved == true && mounted) {
                setState(() => _minimizeToTray = value);
              }
            },
    );
  }
}
