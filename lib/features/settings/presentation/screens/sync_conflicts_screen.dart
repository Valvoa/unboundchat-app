// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/empty_state.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../data/providers/settings_sync_controller.dart';
import '../widgets/settings_scaffold.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

class SyncConflictsScreen extends ConsumerStatefulWidget {
  const SyncConflictsScreen({super.key});

  @override
  ConsumerState<SyncConflictsScreen> createState() =>
      _SyncConflictsScreenState();
}

class _SyncConflictsScreenState extends ConsumerState<SyncConflictsScreen> {
  List<SettingsSyncConflict> _conflicts = [];
  final Set<(String, int)> _resolvedIds = {};
  bool _isLoading = true;
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    _loadConflicts();
  }

  Future<void> _loadConflicts({bool silent = false}) async {
    final conflicts = await runGuardedAction<List<SettingsSyncConflict>>(
      context,
      event: LogEvents.syncConflictsLoadDegraded,
      within: InteractionBudgets.storage,
      setBusy: silent ? (_) {} : (busy) => setState(() => _isLoading = busy),
      failureMessage: (l10n) => l10n.couldNotLoadThisSection,
      action: ref.read(settingsSyncControllerProvider).getAllConflicts,
    );
    if (!mounted) return;
    if (conflicts == null) {
      setState(() => _loadFailed = true);
      return;
    }

    setState(() {
      _conflicts = conflicts
          .where(
            (conflict) =>
                !_resolvedIds.contains((conflict.entityType, conflict.id)),
          )
          .toList();
      _loadFailed = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.syncConflicts,
      actions: [
        if (_conflicts.isNotEmpty) _ResolveAllMenu(onSelect: _resolveAll),
        const SizedBox(width: 4),
      ],
      child: _isLoading
          ? Center(
              child: CircularProgressIndicator(color: context.chroma.accent),
            )
          : _loadFailed && _conflicts.isEmpty
          ? _LoadFailedState(l10n: l10n)
          : _conflicts.isEmpty
          ? _EmptyState(l10n: l10n)
          : RefreshIndicator(
              color: context.chroma.accent,
              onRefresh: () => _loadConflicts(),
              child: ListView.builder(
                padding: EdgeInsets.fromLTRB(
                  0,
                  AppSpacing.s,
                  0,
                  24 + MediaQuery.of(context).padding.bottom,
                ),
                itemCount: _conflicts.length,
                itemBuilder: (context, index) {
                  final conflict = _conflicts[index];
                  return Padding(
                    key: ValueKey((conflict.entityType, conflict.id)),
                    padding: const EdgeInsets.only(bottom: AppSpacing.s),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SectionHeader(label: conflict.localTitle),
                        _ConflictCard(
                          conflict: conflict,
                          onResolve: (res) => _resolveConflict(conflict, res),
                          onRemove: () {
                            _resolvedIds.add((
                              conflict.entityType,
                              conflict.id,
                            ));
                            setState(
                              () => _conflicts.removeWhere(
                                (entry) =>
                                    entry.entityType == conflict.entityType &&
                                    entry.id == conflict.id,
                              ),
                            );
                            unawaited(_loadConflicts(silent: true));
                          },
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
    );
  }

  Future<bool> _resolveConflict(
    SettingsSyncConflict conflict,
    SettingsConflictResolution resolution,
  ) async {
    try {
      await bounded(
        Future<void>.sync(
          () => ref
              .read(settingsSyncControllerProvider)
              .resolveConflict(conflict, resolution),
        ),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.syncConflictResolveFailed,
      );
      if (mounted) {
        AppFeedback.success(
          context,
          AppLocalizations.of(context)!.conflictResolved,
        );
      }
      return true;
    } catch (e) {
      if (e is SyncConflictChangedException) {
        await _loadConflicts();
        if (mounted) {
          final l10n = AppLocalizations.of(context)!;
          AppFeedback.warning(context, l10n.conflictChangedWhileResolving);
        }
        return false;
      }
      if (mounted) {
        final l10n = AppLocalizations.of(context)!;
        AppFeedback.error(context, l10n.syncConflictResolutionFailed);
      }
      return false;
    }
  }

  Future<void> _resolveAll(SettingsConflictResolution resolution) async {
    final l10n = AppLocalizations.of(context)!;

    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(l10n.resolveAllConflicts),
        content: Text(l10n.resolveAllConflictsWarning),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(l10n.resolve),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      final result = await bounded(
        Future<SettingsConflictResolutionBatchResult>.sync(
          () => ref
              .read(settingsSyncControllerProvider)
              .resolveAllConflicts(resolution),
        ),
        within: InteractionBudgets.network,
        onTimeout: LogEvents.syncConflictResolveAllFailed,
      );
      await _loadConflicts();
      if (mounted) {
        if (result.failed == 0) {
          AppFeedback.success(context, l10n.conflictsResolved(result.resolved));
        } else if (result.resolved > 0) {
          AppFeedback.warning(
            context,
            l10n.conflictsResolvedPartial(result.resolved, result.total),
          );
        } else {
          AppFeedback.error(context, l10n.syncConflictResolutionFailed);
        }
      }
    } catch (e) {
      if (mounted) {
        AppFeedback.error(context, l10n.syncConflictResolutionFailed);
      }
    }
  }
}

class _ResolveAllMenu extends StatelessWidget {
  final ValueChanged<SettingsConflictResolution> onSelect;
  const _ResolveAllMenu({required this.onSelect});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopupMenuButton<SettingsConflictResolution>(
      icon: Icon(
        AppIcons.listChecks,
        color: context.chroma.textSecondary,
        size: 20,
      ),
      tooltip: l10n.resolveAll,
      color: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.rM,
        side: BorderSide(color: context.chroma.borderSubtle, width: 1),
      ),
      onSelected: onSelect,
      itemBuilder: (context) => [
        PopupMenuItem(
          value: SettingsConflictResolution.keepLocal,
          child: _MenuItem(
            icon: AppIcons.phoneAndroid,
            label: l10n.keepAllLocal,
          ),
        ),
        PopupMenuItem(
          value: SettingsConflictResolution.keepRemote,
          child: _MenuItem(icon: AppIcons.cloud, label: l10n.keepAllRemote),
        ),
        PopupMenuItem(
          value: SettingsConflictResolution.keepBoth,
          child: _MenuItem(icon: AppIcons.contentCopy, label: l10n.keepAllBoth),
        ),
      ],
    );
  }
}

class _MenuItem extends StatelessWidget {
  final IconData icon;
  final String label;
  const _MenuItem({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, color: context.chroma.textPrimary, size: 16),
        const SizedBox(width: AppSpacing.s),
        Text(
          label,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textPrimary,
          ),
        ),
      ],
    );
  }
}

class _ConflictCard extends StatefulWidget {
  final SettingsSyncConflict conflict;
  final Future<bool> Function(SettingsConflictResolution) onResolve;
  final VoidCallback onRemove;

  const _ConflictCard({
    required this.conflict,
    required this.onResolve,
    required this.onRemove,
  });

  @override
  State<_ConflictCard> createState() => _ConflictCardState();
}

class _ConflictCardState extends State<_ConflictCard> {
  bool _busy = false;
  bool _resolved = false;

  Future<void> _resolve(
    SettingsConflictResolution resolution,
    BuildContext target,
  ) async {
    if (_busy) return;
    setState(() => _busy = true);
    final success = await widget.onResolve(resolution);
    if (!mounted || !target.mounted) return;
    if (!success) {
      setState(() => _busy = false);
      return;
    }
    PixelFx.burstAt(
      context,
      target: target,
      spec: const PixelBurst(n: 12, tone: PixelTone.success),
    );
    setState(() => _resolved = true);
    if (!AppMotion.reduce(context)) {
      await Future<void>.delayed(AppMotionFx.conflictRemoveHold);
    }
    if (mounted) widget.onRemove();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final conflict = widget.conflict;
    final isConversation = conflict.entityType == 'conversation';
    final typeIcon = isConversation
        ? AppIcons.chatBubbleOutline
        : AppIcons.messageOutlined;

    return AnimatedOpacity(
      opacity: _resolved ? 0 : 1,
      duration: AppMotion.accessible(context, AppMotion.fast),
      child: Container(
        margin: const EdgeInsetsDirectional.symmetric(horizontal: AppSpacing.l),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          borderRadius: AppRadius.rM,
          border: Border.all(color: context.chroma.borderSubtle, width: 1),
        ),
        padding: const EdgeInsets.all(AppSpacing.m),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: _ConflictSide(
                    icon: typeIcon,
                    label: l10n.thisDevice,
                    title: conflict.localTitle,
                    updatedAt: conflict.localUpdatedAt,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: _ConflictSide(
                    icon: AppIcons.cloud,
                    label: l10n.cloudData,
                    title:
                        conflict.remoteTitle ??
                        l10n.revisionCompareUnavailableTitle,
                    updatedAt: conflict.remoteUpdatedAt,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.m),
            Wrap(
              alignment: WrapAlignment.start,
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.s,
              children: [
                Builder(
                  builder: (pillContext) => PillChip(
                    icon: AppIcons.phoneAndroid,
                    label: l10n.keepLocal,
                    onTap: _busy
                        ? null
                        : () => _resolve(
                            SettingsConflictResolution.keepLocal,
                            pillContext,
                          ),
                  ),
                ),
                Builder(
                  builder: (pillContext) => PillChip(
                    icon: AppIcons.cloud,
                    label: l10n.keepRemote,
                    onTap: _busy
                        ? null
                        : () => _resolve(
                            SettingsConflictResolution.keepRemote,
                            pillContext,
                          ),
                  ),
                ),
                Builder(
                  builder: (pillContext) => PillChip(
                    icon: AppIcons.contentCopy,
                    label: l10n.keepBoth,
                    onTap: _busy
                        ? null
                        : () => _resolve(
                            SettingsConflictResolution.keepBoth,
                            pillContext,
                          ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ConflictSide extends StatelessWidget {
  final IconData icon;
  final String label;
  final String title;
  final DateTime? updatedAt;

  const _ConflictSide({
    required this.icon,
    required this.label,
    required this.title,
    required this.updatedAt,
  });

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: c.surfaceRaised,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 12, color: c.textTertiary),
              const SizedBox(width: AppSpacing.xs),
              Flexible(
                child: Text(
                  label.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.metaMono.copyWith(color: c.textTertiary),
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: AppTypography.supporting.copyWith(color: c.textPrimary),
          ),
          if (updatedAt != null) ...[
            const SizedBox(height: AppSpacing.s),
            Text(
              MaterialLocalizations.of(context).formatShortDate(updatedAt!),
              style: AppTypography.metaMono.copyWith(color: c.textDisabled),
            ),
          ],
        ],
      ),
    );
  }
}

class _EmptyState extends StatelessWidget {
  final AppLocalizations l10n;
  const _EmptyState({required this.l10n});

  @override
  Widget build(BuildContext context) {
    return OpenRailEmptyState(
      title: l10n.noConflicts,
      message: l10n.noConflictsDescription,
    );
  }
}

class _LoadFailedState extends StatelessWidget {
  final AppLocalizations l10n;
  const _LoadFailedState({required this.l10n});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xl),
        child: Text(
          l10n.couldNotLoadThisSection,
          style: AppTypography.rowTitle.copyWith(
            color: context.chroma.textSecondary,
          ),
          textAlign: TextAlign.center,
        ),
      ),
    );
  }
}
