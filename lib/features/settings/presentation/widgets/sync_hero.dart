// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import 'sync_status_indicator.dart';

/// The device, encrypted link, and cloud reflect the actual sync state.
class SyncHero extends StatefulWidget {
  const SyncHero({
    required this.enabled,
    required this.busy,
    required this.status,
    this.onSyncNow,
    this.showAccountScope = false,
    super.key,
  });

  final bool enabled;
  final bool busy;
  final String status;
  final VoidCallback? onSyncNow;
  final bool showAccountScope;

  @override
  State<SyncHero> createState() => _SyncHeroState();
}

class _SyncHeroState extends State<SyncHero>
    with SingleTickerProviderStateMixin {
  late final AnimationController _travel = AnimationController(
    vsync: this,
    duration: AppMotionFx.syncTravel,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(SyncHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncMotion();
  }

  void _syncMotion() {
    AppMotion.syncRepeating(
      context,
      _travel,
      active: widget.enabled && AppMotionFx.ambientLoopsEnabled,
    );
  }

  @override
  void dispose() {
    _travel.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 16, 16, 0),
      child: OpenCornerBox(
        background: c.surface,
        padding: const EdgeInsetsDirectional.all(18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Semantics(
              label: widget.enabled ? l10n.syncEnabled : l10n.syncDisabled,
              child: ExcludeSemantics(
                child: Row(
                  children: [
                    const _Tile(icon: AppIcons.phoneAndroid),
                    Expanded(
                      child: _Link(animation: _travel, enabled: widget.enabled),
                    ),
                    SizedBox.square(
                      dimension: 34,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: c.successContainer,
                          shape: BoxShape.circle,
                        ),
                        child: Icon(AppIcons.lock, size: 16, color: c.success),
                      ),
                    ),
                    Expanded(
                      child: _Link(
                        animation: _travel,
                        enabled: widget.enabled,
                        reverse: true,
                      ),
                    ),
                    const _Tile(icon: AppIcons.cloud),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              widget.enabled ? l10n.syncEnabled : l10n.syncDisabled,
              style: AppTypography.sheetTitle.copyWith(color: c.textPrimary),
            ),
            const SizedBox(height: 2),
            Text(
              widget.status,
              style: AppTypography.supporting.copyWith(color: c.textTertiary),
            ),
            if (widget.onSyncNow != null) ...[
              const SizedBox(height: 16),
              OutlinedButton.icon(
                onPressed: widget.busy ? null : widget.onSyncNow,
                icon: widget.busy
                    ? AnimatedSyncIcon(color: c.accent, size: 16)
                    : const Icon(AppIcons.sync, size: 16),
                label: Text(widget.busy ? l10n.syncing : l10n.syncNow),
              ),
              if (widget.showAccountScope && !widget.enabled) ...[
                const SizedBox(height: AppSpacing.s),
                Text(
                  l10n.legacyGuestWorkspaceSyncAccountScope,
                  style: AppTypography.supporting.copyWith(
                    color: c.textTertiary,
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({required this.icon});

  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return SizedBox.square(
      dimension: 44,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: c.surfaceRaised,
          borderRadius: AppRadius.rS,
        ),
        child: Icon(icon, size: 20, color: c.textSecondary),
      ),
    );
  }
}

class _Link extends StatelessWidget {
  const _Link({
    required this.animation,
    required this.enabled,
    this.reverse = false,
  });

  final Animation<double> animation;
  final bool enabled;
  final bool reverse;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Padding(
      padding: const EdgeInsetsDirectional.symmetric(horizontal: 8),
      child: SizedBox(
        height: 12,
        child: LayoutBuilder(
          builder: (context, constraints) => AnimatedBuilder(
            animation: animation,
            builder: (context, _) => Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  height: 2,
                  decoration: BoxDecoration(
                    color: c.borderSubtle,
                    borderRadius: BorderRadius.circular(1),
                  ),
                ),
                if (enabled && !AppMotion.reduce(context))
                  for (var index = 0; index < 3; index++)
                    PositionedDirectional(
                      start:
                          (constraints.maxWidth - 4) *
                          ((reverse ? 1 - animation.value : animation.value) +
                                  index *
                                      AppMotionFx
                                          .syncTravelPhase
                                          .inMilliseconds /
                                      AppMotionFx.syncTravel.inMilliseconds)
                              .remainder(1),
                      child: SizedBox.square(
                        key: ValueKey('sync-travel-$index'),
                        dimension: 4,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: c.accent,
                            borderRadius: BorderRadius.circular(1),
                          ),
                        ),
                      ),
                    ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
