// SPDX-License-Identifier: MIT
import '../desktop/sidebar_toggle.dart';
import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show ValueListenable;

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../hermes/hermes_native_control.dart';
import '../native_controls/hermes_native_control_labels.dart';
import 'hermes_catch_up_indicator.dart' show HermesCatchUpSubtitle;
import 'hermes_status_pulse.dart';

/// One compact row for both standalone and embedded Hermes chats.
class HermesChatHeader extends StatefulWidget {
  const HermesChatHeader({
    super.key,
    required this.title,
    this.connected,
    this.networkOffline = false,
    this.connectionListenable,
    this.availabilityLabel,
    this.catchingUp = false,
    this.onBack,
    this.onSearch,
    this.onControlSelected,
    this.onStop,
    this.onEnginePicker,
    this.engineLabel,
    this.privacyIndicator,
    this.modeLabel,
    this.onOpenAgent,
    this.showAgentIdentity = true,
  });

  /// Restricted/loading conversations do not have an agent identity yet.
  final bool showAgentIdentity;
  final Widget? privacyIndicator;
  final String? modeLabel;
  final VoidCallback? onOpenAgent;
  final String title;
  final bool? connected;
  final bool networkOffline;

  /// Connection updates repaint only the existing status heading.
  final ValueListenable<({bool? connected, bool catchingUp})>?
  connectionListenable;

  /// Saved agent availability before the first message creates a chat.
  final String? availabilityLabel;
  final bool catchingUp;
  final VoidCallback? onBack;
  final VoidCallback? onSearch;
  final VoidCallback? onEnginePicker;
  final String? engineLabel;

  /// The screen captures and checks its current conversation owner.
  final ValueChanged<HermesNativeControl>? onControlSelected;

  /// The typed Stop action for an existing OpenClaw conversation.
  final VoidCallback? onStop;

  @override
  State<HermesChatHeader> createState() => _HermesChatHeaderState();
}

class _HermesChatHeaderState extends State<HermesChatHeader> {
  bool _catchUpVisible = false;
  bool _menuOpen = false;

  Future<void> _showActions(BuildContext triggerContext) async {
    if (_menuOpen) return;
    _menuOpen = true;
    final onControl = widget.onControlSelected;
    final onSearch = widget.onSearch;
    final l10n = AppLocalizations.of(context)!;
    final profile = AgentIdentityScope.profileOf(context);
    final capabilities = profile.capabilities;
    final onStop = profile.engine == AgentEngineKind.openclaw
        ? widget.onStop
        : null;
    final overlay =
        Overlay.of(context).context.findRenderObject()! as RenderBox;
    final trigger = triggerContext.findRenderObject()! as RenderBox;
    final bottom = trigger.localToGlobal(
      Offset(
        Directionality.of(context) == TextDirection.rtl
            ? 0
            : trigger.size.width,
        trigger.size.height,
      ),
      ancestor: overlay,
    );
    final selected = await showAppMenu<Object>(
      context: context,
      position: RelativeRect.fromLTRB(
        bottom.dx,
        bottom.dy,
        bottom.dx,
        bottom.dy,
      ),
      items: [
        for (final control in [
          if (onStop != null) HermesNativeControl.stop,
          if (onControl != null) ...[
            HermesNativeControl.rename,
            if (capabilities.branch) HermesNativeControl.branchHere,
            if (capabilities.rollback) HermesNativeControl.rollbackList,
            if (capabilities.modelSwitch) HermesNativeControl.modelOverride,
          ],
        ])
          PopupMenuItem(
            value: control,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Align(
                alignment: AlignmentDirectional.centerStart,
                child: Semantics(
                  button: true,
                  label: control == HermesNativeControl.stop ? l10n.stop : null,
                  excludeSemantics: control == HermesNativeControl.stop,
                  child: Text(hermesNativeControlLabel(l10n, control)),
                ),
              ),
            ),
          ),
        if (onSearch != null)
          PopupMenuItem(
            value: 'search',
            child: Semantics(button: true, child: Text(l10n.search)),
          ),
      ],
    );
    _menuOpen = false;
    if (!mounted) return;
    if (selected == HermesNativeControl.stop) {
      if (onStop == widget.onStop &&
          AgentIdentityScope.profileOf(context).engine ==
              AgentEngineKind.openclaw) {
        onStop?.call();
      }
    } else if (selected is HermesNativeControl &&
        onControl == widget.onControlSelected) {
      onControl?.call(selected);
    } else if (selected == 'search' && onSearch == widget.onSearch) {
      onSearch?.call();
    }
  }

  void _onCatchUpVisible(bool visible) {
    if (_catchUpVisible != visible) {
      setState(() => _catchUpVisible = visible);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = AgentIdentityScope.profileOf(context);
    final awaitingApproval =
        profile.state == AgentProfileState.approvalRequired;
    final onEnginePicker = profile.capabilities.modelSwitch
        ? widget.onEnginePicker
        : null;
    final expandSidebar = SidebarExpandScope.of(context);
    final onBack = widget.onBack;
    final onSearch = widget.onSearch;
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final compact = MediaQuery.textScalerOf(context).scale(1) > 1.5;
    Widget buildHeading(bool? connected, bool catchingUp) {
      connected = widget.networkOffline
          ? false
          : agentConnectionStatus(profile, connected);
      final status =
          (widget.networkOffline ? l10n.notConnected : null) ??
          (awaitingApproval ? l10n.agentWaitingForApproval : null) ??
          (profile.state == AgentProfileState.unreachable
              ? l10n.notConnected
              : widget.availabilityLabel) ??
          switch (connected) {
            true => l10n.connected,
            false => l10n.notConnected,
            null => null,
          };
      final visual = Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (compact) ...[
                HermesStatusPulse(
                  attention: awaitingApproval,
                  connected: connected == true,
                  pulsing:
                      !awaitingApproval && connected == true && !catchingUp,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Semantics(
                  liveRegion: compact,
                  value: compact
                      ? [
                          ?status,
                          ?widget.modeLabel,
                          if (widget.modeLabel != null)
                            l10n.hermesChatSimpleModeSemantics,
                          if (_catchUpVisible) l10n.syncing,
                        ].join(' · ')
                      : widget.modeLabel == null
                      ? null
                      : l10n.hermesChatSimpleModeSemantics,
                  child: Text(
                    widget.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.rowTitle.copyWith(
                      color: chroma.textPrimary,
                    ),
                  ),
                ),
              ),
            ],
          ),
          Offstage(
            offstage: compact,
            child: Row(
              children: [
                HermesStatusPulse(
                  attention: awaitingApproval,
                  connected: connected == true,
                  pulsing:
                      !awaitingApproval &&
                      !compact &&
                      connected == true &&
                      !catchingUp,
                ),
                const SizedBox(width: 6),
                if (status != null)
                  Flexible(
                    child: Text.rich(
                      TextSpan(
                        text: status,
                        children: [
                          if (widget.modeLabel != null)
                            TextSpan(
                              text: ' · ${widget.modeLabel}',
                              style: TextStyle(color: chroma.textTertiary),
                            ),
                        ],
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.supporting.copyWith(
                        fontSize: 11,
                        color: awaitingApproval
                            ? chroma.warning
                            : connected == true
                            ? chroma.success
                            : chroma.textTertiary,
                      ),
                    ),
                  ),
                HermesCatchUpSubtitle(
                  catchingUp: catchingUp,
                  leadingSeparator: status != null,
                  onVisibilityChanged: _onCatchUpVisible,
                  color: awaitingApproval
                      ? chroma.warning
                      : connected == true
                      ? chroma.success
                      : chroma.textTertiary,
                ),
              ],
            ),
          ),
        ],
      );
      final onTap = awaitingApproval ? widget.onOpenAgent : onEnginePicker;
      return Semantics(
        label: awaitingApproval
            ? l10n.hermesAgents
            : '${widget.title}, ${widget.engineLabel ?? AgentIdentityScope.nameOf(context)}',
        value: [?status, if (_catchUpVisible) l10n.syncing].join(' · '),
        onTapHint: awaitingApproval ? null : l10n.chooseAgentOrModel,
        button: onTap != null,
        child: onTap == null
            ? ExcludeSemantics(child: visual)
            : Interactive(
                style: InteractiveStyle.action,
                padding: EdgeInsets.zero,
                onTap: onTap,
                child: ExcludeSemantics(child: visual),
              ),
      );
    }

    final connection = widget.connectionListenable;
    final heading = connection == null
        ? buildHeading(widget.connected, widget.catchingUp)
        : ValueListenableBuilder<({bool? connected, bool catchingUp})>(
            valueListenable: connection,
            builder: (context, status, child) =>
                buildHeading(status.connected, status.catchingUp),
          );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: chroma.chrome,
        border: Border(bottom: BorderSide(color: chroma.borderSubtle)),
      ),
      child: SizedBox(
        height: 56,
        child: Padding(
          padding: EdgeInsetsDirectional.only(
            start: onBack == null ? 16 : 8,
            end: 12,
          ),
          child: Row(
            children: [
              if (expandSidebar != null) ...[
                expandSidebar,
                const SizedBox(width: AppSpacing.xs),
              ],
              if (onBack != null) ...[
                IconButton(
                  onPressed: onBack,
                  tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  icon: Transform.flip(
                    flipX: rtl,
                    child: const Icon(AppIcons.arrowBack, size: 20),
                  ),
                ),
                const SizedBox(width: AppSpacing.xs),
              ],
              Container(
                width: 28,
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: chroma.pSelf.withValues(alpha: .18),
                  borderRadius: BorderRadius.circular(AppRadius.tileSm),
                ),
                child: Text(
                  profile.engineName[0],
                  style: AppTypography.keyMono.copyWith(
                    color: chroma.pSelf,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(child: heading),
              ?widget.privacyIndicator,
              if (widget.onControlSelected != null ||
                  widget.onStop != null &&
                      profile.engine == AgentEngineKind.openclaw)
                Builder(
                  builder: (triggerContext) => IconButton(
                    key: const ValueKey('hermes-actions-button'),
                    tooltip: l10n.moreActions,
                    constraints: const BoxConstraints(
                      minWidth: 44,
                      minHeight: 44,
                    ),
                    onPressed: () => _showActions(triggerContext),
                    icon: const Icon(AppIcons.moreVert, size: 20),
                  ),
                )
              else if (onSearch != null)
                IconButton(
                  key: const ValueKey('hermes-search-button'),
                  onPressed: onSearch,
                  tooltip: l10n.search,
                  constraints: const BoxConstraints(
                    minWidth: 44,
                    minHeight: 44,
                  ),
                  icon: const Icon(AppIcons.search, size: 20),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
