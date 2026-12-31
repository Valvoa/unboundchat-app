// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/log_events.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../data/providers/device_management_provider.dart';
import '../widgets/subscription_widgets.dart' show FeatureTint;
import 'package:unboundchat/core/config/app_chroma.dart';

/// Every live sign-in, with confirmed sign-out for other devices.
///
/// Uses the shared settings frame and an accent-container summary card showing
/// devices used, then SettingsRows for each registered device.
class DeviceManagementScreen extends ConsumerWidget {
  const DeviceManagementScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final devicesAsync = ref.watch(userDevicesProvider);
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.devices,
      child: devicesAsync.when(
        data: (devices) => _buildBody(context, ref, devices, l10n),
        loading: () => Center(
          child: CircularProgressIndicator(color: context.chroma.accent),
        ),
        error: (error, stack) {
          AppLogger.instance.event(
            LogEvents.subscriptionDevicesLoadFailed,
            fields: asyncReadFailureFields(error),
            error: error,
            stackTrace: stack,
          );
          return _buildErrorState(context, ref, l10n);
        },
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    WidgetRef ref,
    List<DeviceInfo> devices,
    AppLocalizations l10n,
  ) {
    if (devices.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: context.chroma.accentContainer,
                  shape: BoxShape.circle,
                  border: Border.all(color: context.chroma.accentBorder),
                ),
                child: Icon(
                  AppIcons.devices,
                  size: 28,
                  color: context.chroma.accent,
                ),
              ),
              const SizedBox(height: AppSpacing.l),
              Text(
                l10n.noDevicesRegistered,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
          child: _SummaryCard(used: devices.length),
        ),
        if (devices.any((device) => !device.canSignOut))
          Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.deviceSessionRegistrationUnavailable,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
                Interactive(
                  style: InteractiveStyle.action,
                  semanticLabel: l10n.retry,
                  onTap: () => ref.invalidate(userDevicesProvider),
                  padding: const EdgeInsets.all(AppSpacing.m),
                  child: Text(l10n.retry),
                ),
              ],
            ),
          ),
        const SizedBox(height: AppSpacing.l),
        SectionHeader(label: l10n.signedInDevices),
        const SizedBox(height: AppSpacing.s),
        SettingsCard(
          children: devices
              .map(
                (device) => _DeviceRow(
                  device: device,
                  onDeactivate: device.isCurrentDevice || !device.canSignOut
                      ? null
                      : () => _confirmDeactivate(context, ref, device),
                ),
              )
              .toList(),
        ),
      ],
    );
  }

  Widget _buildErrorState(
    BuildContext context,
    WidgetRef ref,
    AppLocalizations l10n,
  ) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(AppIcons.errorOutline, size: 40, color: context.chroma.danger),
            const SizedBox(height: AppSpacing.m),
            Text(
              l10n.failedToLoadDevices,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            Interactive(
              style: InteractiveStyle.cta,
              onTap: () => ref.invalidate(userDevicesProvider),
              semanticLabel: l10n.retry,
              borderRadius: BorderRadius.circular(AppRadius.s),
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.l,
                vertical: AppSpacing.m,
              ),
              child: Text(
                l10n.retry,
                style: AppTypography.controlLabel.copyWith(
                  color: context.chroma.onAccent,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _confirmDeactivate(
    BuildContext context,
    WidgetRef ref,
    DeviceInfo device,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => _DeactivateDialog(
        title: l10n.signOut,
        message: l10n.deactivateDeviceMessage(
          device.deviceName ?? device.platform,
        ),
        cancelLabel: l10n.cancel,
        confirmLabel: l10n.signOut,
        onConfirm: (setBusy) async {
          final service = ref.read(deviceManagementServiceProvider);
          final deactivated = await runGuardedAction<bool>(
            dialogContext,
            event: LogEvents.subscriptionDeviceDeactivationFailed,
            action: () async {
              await service.deactivateDevice(device.deviceId);
              return true;
            },
            within: InteractionBudgets.network,
            setBusy: setBusy,
            failureMessage: (l10n) => l10n.deviceDeactivationUnconfirmed,
          );

          // A timed-out write is unknown: refreshing after either outcome is
          // safe reconciliation and lets the list reflect the server's truth.
          ref.invalidate(userDevicesProvider);
          return deactivated == true;
        },
      ),
    );

    if (confirmed != true || !context.mounted) return;
    AppFeedback.success(context, l10n.signedOut);
  }
}

class _SummaryCard extends StatelessWidget {
  final int used;

  const _SummaryCard({required this.used});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return StateCard(
      icon: AppIcons.devices,
      tone: StateCardTone.acc,
      title: AppConfig.kSubscriptionsEnabled
          ? l10n.signedInDeviceCount(used)
          : '${l10n.signedInDevices}: $used',
      subtitle: AppConfig.kSubscriptionsEnabled
          ? l10n.proDeviceLimitDescription
          : l10n.signedInDevices,
      margin: EdgeInsets.zero,
    );
  }
}

class _DeviceRow extends StatelessWidget {
  final DeviceInfo device;
  final VoidCallback? onDeactivate;

  const _DeviceRow({required this.device, this.onDeactivate});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final platform = switch (device.platform) {
      'android' => 'Android',
      'ios' => 'iOS',
      'windows' => 'Windows',
      'macos' => 'macOS',
      'linux' => 'Linux',
      _ => l10n.unknown,
    };
    final subtitle = device.lastActiveAt != null
        ? '$platform · ${l10n.lastActive}: '
              '${DateFormat.yMMMd(l10n.localeName).add_jm().format(device.lastActiveAt!.toLocal())}'
        : platform;

    return SettingsRow(
      icon: _platformIcon(device.platform),
      title: device.deviceName ?? platform,
      subtitle: subtitle,
      iconTint: device.isCurrentDevice
          ? FeatureTint.primary
          : FeatureTint.neutral,
      iconColor: device.isCurrentDevice ? null : context.chroma.textSecondary,
      showChevron: false,
      trailing: device.isCurrentDevice
          ? const SizedBox(height: 44, child: Center(child: _ThisDevicePill()))
          : (onDeactivate != null
                ? _DeactivateAction(
                    onTap: onDeactivate!,
                    deviceName: device.deviceName ?? platform,
                  )
                : null),
    );
  }

  IconData _platformIcon(String platform) {
    switch (platform) {
      case 'android':
        return AppIcons.phoneAndroid;
      case 'ios':
        return AppIcons.phoneIphone;
      case 'windows':
        return AppIcons.desktopWindows;
      case 'macos':
        return AppIcons.desktopMac;
      case 'linux':
        return AppIcons.computer;
      default:
        return AppIcons.devices;
    }
  }
}

class _ThisDevicePill extends StatelessWidget {
  const _ThisDevicePill();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 110),
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.s,
          vertical: AppSpacing.xs,
        ),
        decoration: BoxDecoration(
          color: context.chroma.accentContainer,
          borderRadius: AppRadius.rPill,
          border: Border.all(color: context.chroma.accentBorder),
        ),
        child: Text(
          l10n.thisDevice,
          style: AppTypography.compactLabel.copyWith(
            color: context.chroma.accentInk,
          ),
        ),
      ),
    );
  }
}

class _DeactivateAction extends StatelessWidget {
  final VoidCallback onTap;

  final String deviceName;

  const _DeactivateAction({required this.onTap, required this.deviceName});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      container: true,
      child: Interactive(
        style: InteractiveStyle.action,
        onTap: onTap,
        semanticLabel: '${l10n.signOut}: $deviceName',
        child: SizedBox(
          width: 44,
          height: 44,
          child: Icon(
            AppIcons.logout,
            size: 18,
            color: context.chroma.textSecondary,
          ),
        ),
      ),
    );
  }
}

class _DeactivateDialog extends StatefulWidget {
  final String title;
  final String message;
  final String cancelLabel;
  final String confirmLabel;
  final Future<bool> Function(void Function(bool busy) setBusy) onConfirm;

  const _DeactivateDialog({
    required this.title,
    required this.message,
    required this.cancelLabel,
    required this.confirmLabel,
    required this.onConfirm,
  });

  @override
  State<_DeactivateDialog> createState() => _DeactivateDialogState();
}

class _DeactivateDialogState extends State<_DeactivateDialog> {
  bool _busy = false;

  void _setBusy(bool busy) {
    if (!mounted) return;
    setState(() => _busy = busy);
  }

  Future<void> _confirm() async {
    final deactivated = await widget.onConfirm(_setBusy);
    if (!mounted || !deactivated) return;
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: 380,
        maxHeight: MediaQuery.sizeOf(context).height,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.title,
              style: AppTypography.sectionTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            Text(
              widget.message,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.l),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.s,
              children: [
                _DialogButton(
                  label: widget.cancelLabel,
                  onPressed: _busy ? null : () => Navigator.pop(context, false),
                ),
                _DialogButton(
                  label: widget.confirmLabel,
                  filled: true,
                  busy: _busy,
                  onPressed: _busy ? null : _confirm,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _DialogButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final bool filled;
  final bool busy;

  const _DialogButton({
    required this.label,
    required this.onPressed,
    this.filled = false,
    this.busy = false,
  });

  @override
  Widget build(BuildContext context) {
    return Interactive(
      style: filled ? InteractiveStyle.cta : InteractiveStyle.action,
      semanticLabel: label,
      enabled: onPressed != null,
      onTap: onPressed,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.l,
        vertical: AppSpacing.m,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 20),
        child: busy
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Text(
                label,
                style: AppTypography.controlLabel.copyWith(
                  color: filled
                      ? context.chroma.onAccent
                      : context.chroma.textSecondary,
                ),
              ),
      ),
    );
  }
}
