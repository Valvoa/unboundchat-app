// SPDX-License-Identifier: MIT
import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../data/providers/settings_service_providers.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/open_rail/open_rail_switch.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_toggle_row.dart';
import 'set_pin_screen.dart';

class AppLockSettingsScreen extends ConsumerStatefulWidget {
  const AppLockSettingsScreen({super.key});

  @override
  ConsumerState<AppLockSettingsScreen> createState() =>
      _AppLockSettingsScreenState();
}

class _AppLockSettingsScreenState extends ConsumerState<AppLockSettingsScreen> {
  String _modeDescription(BuildContext context, AppLockState state) {
    final l10n = AppLocalizations.of(context)!;
    switch (state.settings.mode) {
      case AppLockMode.disabled:
        return l10n.appLockModeDisabledDesc;
      case AppLockMode.pin:
        return l10n.appLockModePinDesc;
      case AppLockMode.biometric:
        if (!Platform.isWindows &&
            state.authenticationAvailabilityKnown &&
            !state.biometricsAvailable) {
          if (state.platformAuthenticationAvailable) {
            return l10n.unlockWithDeviceCredential;
          }
          return state.appPinAvailable
              ? l10n.appLockModePinDesc
              : l10n.biometricsNotAvailable;
        }
        return Platform.isWindows
            ? l10n.windowsHelloDesc
            : l10n.appLockModeBiometricDesc;
    }
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appLockServiceProvider);
    final service = ref.read(appLockServiceProvider.notifier);
    final settings = state.settings;
    final deviceFallback =
        state.authenticationAvailabilityKnown &&
        !state.biometricsAvailable &&
        state.platformAuthenticationAvailable;
    final l10n = AppLocalizations.of(context)!;
    final delaySegments = [
      for (final delay in const [
        Duration.zero,
        Duration(seconds: 15),
        Duration(seconds: 30),
        Duration(minutes: 1),
        Duration(minutes: 5),
      ])
        PillSegment(value: delay, label: _formatDelay(context, delay)),
    ];

    return SettingsScaffold(
      title: l10n.appLockTitle,
      child: ListView(
        padding: EdgeInsets.only(
          top: AppSpacing.s,
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        children: [
          StateCard(
            icon: settings.isEnabled ? AppIcons.lock : AppIcons.lockOpen,
            tone: settings.isEnabled ? StateCardTone.ok : StateCardTone.acc,
            title: settings.isEnabled
                ? l10n.appLockEnabled
                : l10n.appLockModeDisabled,
            subtitle: settings.isEnabled
                ? _modeDescription(context, state)
                : l10n.appLockEnabledDesc,
            trailing: OpenRailSwitch(
              value: settings.isEnabled,
              semanticLabel: l10n.appLockTitle,
              onChanged: (enabled) => _onModeChanged(
                enabled ? AppLockMode.pin : AppLockMode.disabled,
                service,
              ),
            ),
          ),
          if (settings.isEnabled) ...[
            SectionHeader(label: l10n.lockMethod),
            Padding(
              padding: const EdgeInsetsDirectional.symmetric(
                horizontal: AppSpacing.l,
              ),
              child: PillSegmented<AppLockMode>(
                value: settings.mode,
                segments: [
                  PillSegment(
                    value: AppLockMode.pin,
                    label: l10n.appLockModePin,
                    icon: AppIcons.pin,
                  ),
                  if (settings.mode == AppLockMode.biometric ||
                      (!Platform.isLinux &&
                          (service.biometricsAvailable || deviceFallback)))
                    PillSegment(
                      value: AppLockMode.biometric,
                      label: Platform.isWindows
                          ? l10n.windowsHello
                          : deviceFallback
                          ? l10n.appLockDeviceCredential
                          : l10n.appLockModeBiometric,
                      icon: deviceFallback
                          ? AppIcons.security
                          : AppIcons.fingerprint,
                    ),
                ],
                onChanged: (mode) => _onModeChanged(mode, service),
              ),
            ),
            if (!Platform.isLinux && !service.biometricsAvailable)
              Padding(
                padding: const EdgeInsetsDirectional.symmetric(
                  horizontal: AppSpacing.l,
                  vertical: AppSpacing.s,
                ),
                child: Text(
                  l10n.biometricsNotAvailable,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
              ),
            SectionHeader(label: l10n.options),
            SettingsCard(
              children: [
                SettingsToggleRow(
                  icon: AppIcons.visibility,
                  title: l10n.lockOnBackground,
                  subtitle: l10n.lockOnBackgroundDesc,
                  value: settings.lockOnBackground,
                  onChanged: (value) => service.setLockOnBackground(value),
                ),
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.m),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.lockDelay,
                        style: AppTypography.rowTitle.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.s),
                      if (MediaQuery.sizeOf(context).width < 600)
                        Semantics(
                          container: true,
                          explicitChildNodes: true,
                          child: Wrap(
                            spacing: AppSpacing.s,
                            runSpacing: AppSpacing.s,
                            children: [
                              for (final segment in delaySegments)
                                PillChip(
                                  label: segment.label,
                                  on: settings.lockDelay == segment.value,
                                  onTap: () =>
                                      service.setLockDelay(segment.value),
                                ),
                            ],
                          ),
                        )
                      else
                        PillSegmented<Duration>(
                          value: settings.lockDelay,
                          segments: delaySegments,
                          onChanged: service.setLockDelay,
                        ),
                    ],
                  ),
                ),
              ],
            ),
            if (settings.requiresPin) ...[
              SectionHeader(label: l10n.appLockModePin),
              SettingsCard(
                children: [
                  SettingsRow(
                    icon: AppIcons.pin,
                    title: l10n.changePin,
                    onTap: () => _openSetPinScreen(forSetup: false),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }

  Future<void> _onModeChanged(AppLockMode mode, AppLockService service) async {
    if (mode == AppLockMode.pin && !await service.hasPin()) {
      if (!mounted) return;
      final pinSet = await _openSetPinScreen(forSetup: true);
      if (!pinSet) return;
      // A first setup activates PIN mode before the screen reports success.
      return;
    }

    await service.setMode(mode);
  }

  Future<bool> _openSetPinScreen({required bool forSetup}) async {
    final result = await Navigator.of(context, rootNavigator: true).push<bool>(
      platformPageRoute(builder: (_) => SetPinScreen(forSetup: forSetup)),
    );
    return result ?? false;
  }

  String _formatDelay(BuildContext context, Duration delay) {
    final l10n = AppLocalizations.of(context)!;
    if (delay.inSeconds == 0) return l10n.immediately;
    if (delay.inSeconds < 60) return l10n.secondsFormat(delay.inSeconds);
    if (delay.inMinutes == 1) return l10n.minute(1);
    return l10n.minutes(delay.inMinutes);
  }
}
