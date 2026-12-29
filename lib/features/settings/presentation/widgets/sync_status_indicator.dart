// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../services/subscription/subscription_providers.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/logged_detail.dart';
import '../../data/providers/settings_sync_controller.dart';
import 'sync_sections/sync_status_header.dart'
    show localizedSyncStatusReason, syncPresentationLabel;

/// Compact sync status indicator for the app drawer
///
/// Shows:
/// - Sync disabled: Cloud off icon
/// - Syncing: Animated sync icon
/// - Pending changes: Cloud with badge
/// - All synced: Green cloud check
/// - Error: Red cloud with warning
class SyncStatusIndicator extends ConsumerWidget {
  /// Whether to show as a ListTile (true) or compact icon (false)
  final bool asListTile;

  /// Callback when tapped
  final VoidCallback? onTap;

  /// Clock used for the "last sync" relative time. Injected so tests can
  /// assert the rendered string without depending on the real clock.
  final DateTime Function() clock;

  const SyncStatusIndicator({
    super.key,
    this.asListTile = true,
    this.onTap,
    this.clock = DateTime.now,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final syncStatus = ref.watch(syncPresentationStatusProvider);
    final syncGraceDays = ref.watch(syncGracePeriodRemainingProvider);
    final syncTimeRemaining = ref.watch(syncGracePeriodTimeRemainingProvider);

    if (asListTile) {
      return _buildListTile(
        context,
        syncStatus,
        syncGraceDays: syncGraceDays,
        syncTimeRemaining: syncTimeRemaining,
      );
    } else {
      return _buildCompactIcon(
        context,
        syncStatus,
        syncGraceDays: syncGraceDays,
        syncTimeRemaining: syncTimeRemaining,
      );
    }
  }

  Widget _buildListTile(
    BuildContext context,
    AsyncValue<SyncStatus> syncStatus, {
    int? syncGraceDays,
    Duration? syncTimeRemaining,
  }) {
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);

    return syncStatus.view(
      data: (status) {
        IconData icon;
        Color iconColor;
        String title;
        String? subtitle;

        final effectiveState = status.state;
        switch (effectiveState) {
          case SyncState.syncing:
            icon = AppIcons.sync;
            iconColor = theme.colorScheme.primary;
            title = l10n.syncing;
            subtitle = localizedSyncStatusReason(l10n, status);
            break;

          case SyncState.offline:
            icon = AppIcons.cloudOff;
            iconColor = theme.colorScheme.error;
            title = syncPresentationLabel(l10n, status);
            subtitle = null;
            break;

          case SyncState.error:
            icon = AppIcons.cloudOff;
            iconColor = theme.colorScheme.error;
            title = localizedSyncStatusReason(l10n, status);
            subtitle = null;
            break;

          case SyncState.disabled:
            icon = AppIcons.cloudOff;
            iconColor = theme.colorScheme.outline;
            title = syncPresentationLabel(l10n, status);
            subtitle = l10n.tapToSetup;
            break;

          case SyncState.idle:
            // Grace period warning overrides normal idle display
            if (syncGraceDays != null && syncGraceDays > 0) {
              icon = AppIcons.warning;
              iconColor = Colors.orange;
              title = l10n.syncGracePeriodWarning(syncGraceDays);
              subtitle = l10n.tapToSync;
              break;
            }
            // Last day of grace period - show hours
            if (syncGraceDays != null &&
                syncGraceDays == 0 &&
                syncTimeRemaining != null) {
              final hours = syncTimeRemaining.inHours.clamp(1, 24);
              icon = AppIcons.warning;
              iconColor = Colors.orange;
              title = l10n.syncGracePeriodHoursWarning(hours);
              subtitle = l10n.tapToSync;
              break;
            }
            // Queue changes can happen without emitting a new SyncStatus, so
            // the live provider is authoritative whenever it has a value.
            final pending = status.pendingChanges;
            if (pending > 0) {
              icon = AppIcons.cloudUpload;
              iconColor = Colors.orange;
              title = l10n.pendingChanges(pending);
              subtitle = l10n.tapToSync;
            } else {
              icon = AppIcons.cloudDone;
              iconColor = Colors.green;
              title = l10n.allSynced;
              subtitle = status.lastSyncTime != null
                  ? l10n.lastSync(_formatTime(l10n, status.lastSyncTime!))
                  : null;
            }
        }

        final tile = ListTile(
          leading: _buildAnimatedIcon(effectiveState, icon, iconColor),
          title: Text(title),
          subtitle: subtitle != null
              ? Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis)
              : null,
          onTap: onTap,
          dense: true,
        );
        final technicalError = status.errorMessage;
        return effectiveState == SyncState.error &&
                technicalError != null &&
                technicalError.isNotEmpty
            ? LoggedDetail(
                detail: technicalError,
                event: LogEvents.syncIndicatorStatusReportedFailed,
                child: tile,
              )
            : tile;
      },
      loading: () => ListTile(
        leading: const SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        title: Text(l10n.checkingSyncStatus),
        onTap: onTap,
        dense: true,
      ),
      event: LogEvents.syncIndicatorStatusLoadFailed,
      degradedBecause: 'compact_drawer_row_keeps_its_established_layout',
      degradedInstead: () => ListTile(
        leading: Icon(AppIcons.cloudOff, color: theme.colorScheme.error),
        title: Text(l10n.syncError),
        onTap: onTap,
        dense: true,
      ),
    );
  }

  Widget _buildCompactIcon(
    BuildContext context,
    AsyncValue<SyncStatus> syncStatus, {
    int? syncGraceDays,
    Duration? syncTimeRemaining,
  }) {
    final theme = Theme.of(context);

    return syncStatus.view(
      data: (status) {
        IconData icon;
        Color color;
        Widget? badge;
        String? tooltip = syncPresentationLabel(
          AppLocalizations.of(context)!,
          status,
        );

        final effectiveState = status.state;
        switch (effectiveState) {
          case SyncState.syncing:
            return IconButton(
              icon: _buildAnimatedIcon(
                effectiveState,
                AppIcons.sync,
                theme.colorScheme.primary,
              ),
              onPressed: onTap,
              tooltip: AppLocalizations.of(context)!.syncing,
            );

          case SyncState.offline:
            icon = AppIcons.cloudOff;
            color = theme.colorScheme.error;
            tooltip = syncPresentationLabel(
              AppLocalizations.of(context)!,
              status,
            );
            break;

          case SyncState.error:
            icon = AppIcons.cloudOff;
            color = theme.colorScheme.error;
            break;

          case SyncState.disabled:
            icon = AppIcons.cloudOff;
            color = theme.colorScheme.outline;
            break;
          case SyncState.idle:
            // Grace period: show warning icon
            if (syncGraceDays != null && syncGraceDays > 0) {
              icon = AppIcons.warning;
              color = Colors.orange;
              break;
            }
            // Last day of grace period
            if (syncGraceDays != null &&
                syncGraceDays == 0 &&
                syncTimeRemaining != null) {
              icon = AppIcons.warning;
              color = Colors.orange;
              break;
            }
            // Queue changes can happen without emitting a new SyncStatus, so
            // the live provider is authoritative whenever it has a value.
            final pending = status.pendingChanges;
            if (pending > 0) {
              icon = AppIcons.cloudUpload;
              color = Colors.orange;
              badge = _buildBadge(context, pending);
            } else {
              icon = AppIcons.cloudDone;
              color = Colors.green;
            }
        }

        final iconWidget = IconButton(
          icon: Icon(icon, color: color),
          onPressed: onTap,
          tooltip: tooltip,
        );

        final result = badge != null
            ? Badge(label: badge, child: iconWidget)
            : iconWidget;
        final technicalError = status.errorMessage;
        return effectiveState == SyncState.error &&
                technicalError != null &&
                technicalError.isNotEmpty
            ? LoggedDetail(
                detail: technicalError,
                event: LogEvents.syncIndicatorStatusReportedFailed,
                child: result,
              )
            : result;
      },
      loading: () => IconButton(
        icon: const SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
        onPressed: onTap,
      ),
      event: LogEvents.syncIndicatorStatusLoadFailed,
      degradedBecause: 'icon_sized_status_surface_cannot_fit_an_error_row',
      degradedInstead: () => IconButton(
        icon: Icon(AppIcons.cloudOff, color: theme.colorScheme.error),
        onPressed: onTap,
      ),
    );
  }

  Widget _buildAnimatedIcon(SyncState state, IconData icon, Color color) {
    if (state == SyncState.syncing) {
      return AnimatedSyncIcon(color: color);
    }
    return Icon(icon, color: color);
  }

  Widget _buildBadge(BuildContext context, int count) {
    return Text(
      count > 99 ? '99+' : count.toString(),
      style: const TextStyle(fontSize: 10),
    );
  }

  String _formatTime(AppLocalizations l10n, DateTime time) {
    final diff = clock().difference(time);

    if (diff.inMinutes < 1) {
      return l10n.syncTimeJustNow;
    } else if (diff.inHours < 1) {
      return l10n.syncTimeMinutesAgo(diff.inMinutes);
    } else if (diff.inDays < 1) {
      return l10n.syncTimeHoursAgo(diff.inHours);
    } else {
      return l10n.syncTimeDaysAgo(diff.inDays);
    }
  }
}

/// Animated sync icon that rotates while syncing
class AnimatedSyncIcon extends StatefulWidget {
  final Color color;
  final double size;

  const AnimatedSyncIcon({super.key, this.color = Colors.blue, this.size = 24});

  @override
  State<AnimatedSyncIcon> createState() => _AnimatedSyncIconState();
}

class _AnimatedSyncIconState extends State<AnimatedSyncIcon>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: AppMotion.ambient);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _controller,
      active: true,
      restingValue: 0,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: Tween(begin: 0.0, end: -1.0).animate(_controller),
      child: Icon(AppIcons.sync, color: widget.color, size: widget.size),
    );
  }
}
