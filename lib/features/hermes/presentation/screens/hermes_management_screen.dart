// SPDX-License-Identifier: MIT
import '../../../tasks/presentation/widgets/agent_nav_row.dart';
import 'dart:async';

import '../../hermes_mode_diagnostics.dart';

import '../../../e2e/presentation/widgets/agent_identity_scope.dart';
import '../../../e2e/presentation/widgets/openclaw_approval_note.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/theme.dart' show AppButtonStyles;
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../chat/presentation/desktop/sidebar_toggle.dart';
import '../../../e2e/application/agent_removal_controller.dart';
import '../../../../core/config/spacing.dart';
import '../../../subscription/data/providers/server_alert_providers.dart';
import 'hermes_model_access_page.dart';
import '../widgets/hermes_server_alerts_row.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../../e2e/presentation/pairing_page.dart';
import '../../../e2e/presentation/add_code_page.dart';
import '../../../e2e/data/add_code_availability_provider.dart';
import '../../../e2e/data/e2e_runtime_provider.dart';
import '../../../e2e/data/e2e_gateway_providers.dart';
import '../../../e2e/presentation/devices_screen.dart';
import '../../../byoc/data/byoc_setup_providers.dart';
import '../../../byoc/presentation/byoc_setup_screen.dart';
import '../../hermes_management_controller.dart';
import '../../agent_display_name_provider.dart';
import '../../hermes_history_import_controller.dart';
import 'hermes_history_import_screen.dart';
import '../../hermes_management_models.dart';
import '../../hermes_runtime_sync_status.dart';
import '../../../byoc/data/agent_setup_policy.dart';
import '../../hermes_model_access_summary.dart';
import '../widgets/hermes_enrollment_panel.dart';
import '../widgets/hermes_gateway_section.dart';
import '../widgets/hermes_rich_answers_sheet.dart';
import '../widgets/hermes_management_dialogs.dart';
import '../widgets/hermes_management_notice.dart';
import '../widgets/hermes_not_on_server_section.dart';
import '../../hermes_removed_agents.dart' show HermesDeviceRemovalOutcome;
import '../../../e2e/data/hermes_migration_store.dart';

class HermesManagementScreen extends ConsumerStatefulWidget {
  const HermesManagementScreen({super.key, this.initialGatewayId});

  final String? initialGatewayId;

  @override
  ConsumerState<HermesManagementScreen> createState() =>
      _HermesManagementScreenState();
}

class _HermesManagementScreenState extends ConsumerState<HermesManagementScreen>
    with WidgetsBindingObserver {
  int _permissionGeneration = 0;
  bool _requestingPushPermission = false;
  final _initialAgentKey = GlobalKey();
  final _agentScroll = ScrollController();
  bool _agentRevealScheduled = false;
  bool _revealedInitialAgent = false;
  bool _simpleOpen = false;
  bool _closedIssuingSetup = false;
  (bool, String)? _loggedSimpleChoice;
  (int, int)? _loggedModeCounts;
  final _loggedStateFailures = <String>{};
  final _statusProjections = <String, (String, bool)>{};

  void _recordSimpleChoice(bool open, String reason) {
    if (_loggedSimpleChoice == (open, reason)) return;
    _loggedSimpleChoice = (open, reason);
    recordHermesSimpleChoice(open, reason);
  }

  String _historySubtitle(AppLocalizations l10n, String id) {
    final state = ref.watch(hermesHistoryImportControllerProvider(id));
    final run = state.run;
    if (run?.paused == true) {
      return l10n.hermesImportRowPaused(run!.done, run.total);
    }
    if (state.running) {
      return l10n.hermesImportRowProgress(run!.done, run.total);
    }
    return l10n.hermesImportRowSubtitle;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // The cached topology cannot tell a live agent from one the relay has
    // dropped, so the screen fetches real status as soon as it is shown.
    WidgetsBinding.instance.addPostFrameCallback((_) => _autoRefresh());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      _permissionGeneration++;
    }
    if (state != AppLifecycleState.resumed) return;
    // Resumes are dispatched outside a frame and do not schedule one, so this
    // asks for the refresh directly instead of deferring to a post-frame
    // callback that a settled tree would never run.
    _refreshAgentReachability();
    _autoRefresh();
  }

  @override
  void dispose() {
    _permissionGeneration++;
    _agentScroll.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _autoRefresh() {
    if (!mounted) return;
    unawaited(
      ref.read(hermesManagementControllerProvider.notifier).refreshIfIdle(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    ref.watch(e2eUsableGatewayIdsProvider);
    final encryptedState = ref.watch(hermesE2eGatewaysProvider);
    final encrypted = encryptedState.asData?.value;
    final routeError = encryptedState.error;
    final stateFull =
        routeError is LoggableError &&
        routeError.errorCode == AppErrorCode.e2eProtocolStateFull;
    if (stateFull && _loggedStateFailures.add('routes')) {
      recordHermesProtocolStateFailure(routeError);
    } else if (!stateFull) {
      _loggedStateFailures.remove('routes');
    }
    final state = ref.watch(hermesManagementControllerProvider);
    final controller = ref.read(hermesManagementControllerProvider.notifier);
    final notOnServer = controller.notOnServerGatewayIds;
    final setupOffered = ref.watch(agentSetupOfferedProvider);
    final showAlerts = ref.watch(serverAlertsVisibleProvider);
    final byocPins = setupOffered ? ref.watch(byocEntryPinsProvider) : null;
    final localMigrations = ref.watch(hermesMigrationsProvider).asData?.value;
    final ready = state.access == HermesManagementAccess.ready;
    final busy = state.activeOperation != null;
    final encryptedIds = encrypted?.keys.toList() ?? const <String>[];
    // A legacy gateway already moved to a connector offers no second move.
    final migrated = {
      for (final route in encrypted?.values ?? const <Object?>[])
        if (route case {'legacySource': final String source}) source,
    };
    final relayGateways = state.gateways
        .where((g) => encrypted?.containsKey(g.gatewayId) != true)
        .toList();
    if (relayGateways.any((g) => g.gatewayId == widget.initialGatewayId) &&
        !_revealedInitialAgent &&
        !_agentRevealScheduled) {
      _agentRevealScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _revealInitialAgent(),
      );
    }
    final labels = {
      ...buildHermesGatewayLabels(
        l10n,
        {
          ...encryptedIds,
          ...relayGateways.map((gateway) => gateway.gatewayId),
          ...notOnServer,
        }.toList(),
      ),
      ...ref.watch(agentDisplayNamesProvider),
    };
    // Guest agents authenticate with device keys; a legacy session is irrelevant.
    final guestWithoutLegacySession =
        ref.watch(localDataIdentityProvider).isGuest &&
        state.access == HermesManagementAccess.signedOut;
    final accessMessage = guestWithoutLegacySession
        ? null
        : _accessMessage(l10n, state);
    final resultMessage = stateFull
        ? HermesManagementNotice(
            tone: CalloutTone.error,
            icon: AppIcons.warningAmberOutlined,
            message: l10n.error(AppErrorCode.e2eProtocolStateFull),
          )
        : hermesManagementResultNotice(
            l10n,
            state.lastResult,
            sync: ref.watch(hermesRuntimeSyncStatusProvider),
          );
    final issuing =
        state.activeOperation == HermesManagementOperation.issueEnrollmentCode;
    if (!issuing) _closedIssuingSetup = false;
    // Closing invalidates the controller's setup generation, but the remote
    // request stays busy until it settles. That retired request cannot reopen UI.
    final forcedOpen =
        state.enrollment.status != HermesEnrollmentStatus.none ||
        (issuing && !_closedIssuingSetup);
    final simpleOpen = _simpleOpen || forcedOpen;
    _recordSimpleChoice(simpleOpen, forcedOpen ? 'enrollment_active' : 'user');
    // The open Simple panel explains sign-in itself, next to its Sign In
    // button; a second notice below would repeat it.
    final panelExplainsSignIn =
        simpleOpen &&
        state.access == HermesManagementAccess.signedOut &&
        state.enrollment.status != HermesEnrollmentStatus.active;
    final modeCounts = (
      relayGateways
          .where((g) => localMigrations?.containsKey(g.gatewayId) != true)
          .length,
      encryptedIds.length,
    );
    if (_loggedModeCounts != modeCounts) {
      _loggedModeCounts = modeCounts;
      recordHermesModeCards(modeCounts.$1, modeCounts.$2);
    }

    final expandSidebar = SidebarExpandScope.of(context);
    final keepBackButton =
        expandSidebar != null &&
        ModalRoute.of(context)?.impliesAppBarDismissal == true;

    return SettingsScaffold(
      title: l10n.hermesAgents,
      leadingWidth: keepBackButton ? AppLayout.hitTarget * 2 : null,
      leading: expandSidebar == null
          ? null
          : keepBackButton
          ? Row(
              children: [
                expandSidebar,
                const SizedBox.square(
                  dimension: AppLayout.hitTarget,
                  child: BackButton(),
                ),
              ],
            )
          : Center(child: expandSidebar),
      actions: [
        CircularIconButton(
          icon: AppIcons.refresh,
          tooltip: l10n.hermesRefreshAgents,
          onPressed: ready && !busy ? _refresh : null,
        ),
        const SizedBox(width: AppSpacing.xs),
      ],
      child: ListView(
        key: const ValueKey('hermes-management-scroll'),
        controller: _agentScroll,
        padding: EdgeInsets.only(
          top: AppSpacing.l,
          bottom: AppSpacing.xl + MediaQuery.paddingOf(context).bottom,
        ),
        children: [
          SectionHeader(label: l10n.hermesAddAgentSection),
          SettingsCard(
            children: [
              SettingsRow(
                key: const ValueKey('hermes-e2e-pair'),
                icon: AppIcons.lock,
                title: l10n.hermesModeEncryptedChoiceTitle,
                subtitle: l10n.hermesModeEncryptedChoiceBody,
                subtitleMaxLines: null,
                semanticLabel:
                    '${l10n.hermesModeEncryptedChoiceTitle}. '
                    '${l10n.hermesModeEncryptedChoiceBody}',
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(builder: (_) => const E2ePairingPage()),
                ),
              ),
              MergeSemantics(
                child: Semantics(
                  expanded: simpleOpen,
                  button: true,
                  child: SettingsRow(
                    key: const ValueKey('hermes-simple-choice'),
                    icon: AppIcons.cloud,
                    title: l10n.hermesModeSimpleChoiceTitle,
                    subtitle: l10n.hermesModeSimpleChoiceBody,
                    subtitleMaxLines: null,
                    semanticLabel:
                        '${l10n.hermesModeSimpleChoiceTitle}. '
                        '${l10n.hermesModeSimpleChoiceBody}',
                    showChevron: false,
                    trailing: Icon(
                      simpleOpen ? AppIcons.chevronUp : AppIcons.chevronDown,
                      size: 18,
                      color: context.chroma.textTertiary,
                    ),
                    onTap: () => setState(() => _simpleOpen = !simpleOpen),
                  ),
                ),
              ),
            ],
          ),
          if (simpleOpen) ...[
            const SizedBox(height: AppSpacing.s),
            HermesEnrollmentPanel(
              state: state,
              managementEnabled: ready,
              onIssueEnrollmentCode: () => unawaited(_issueEnrollmentCode()),
              onCloseSetup: () => setState(() {
                _simpleOpen = false;
                _closedIssuingSetup = issuing;
              }),
            ),
          ],
          const SizedBox(height: AppSpacing.m),
          SettingsCard(
            children: [
              if (ref.watch(addCodeAvailabilityProvider(null)).asData?.value ==
                  true)
                const AddCodeEntryRow(),
              if (byocPins != null)
                SettingsRow(
                  key: const ValueKey('hermes-byoc-setup'),
                  icon: AppIcons.server,
                  title: l10n.hermesSetUpServerTitle,
                  subtitle: l10n.hermesSetUpServerSubtitle,
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => ByocSetupScreen(
                        controller: ref.read(byocSetupControllerProvider),
                        onConversations: () => Navigator.of(
                          context,
                        ).popUntil((route) => route.isFirst),
                      ),
                    ),
                  ),
                ),
              // One app-wide guide, so it sits here once instead of under
              // every agent.
              SettingsRow(
                key: const ValueKey('hermes-rich-answers'),
                icon: AppIcons.code,
                title: l10n.hermesRichAnswersTitle,
                onTap: () => showHermesRichAnswersSheet(context),
              ),
              if (showAlerts) const HermesServerAlertsRow(),
            ],
          ),
          if (busy) ...[
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: Semantics(
                label: l10n.loading,
                child: const LinearProgressIndicator(),
              ),
            ),
          ],
          if (accessMessage != null && !panelExplainsSignIn) ...[
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AppCallout(
                tone: accessMessage.tone,
                icon: accessMessage.icon,
                message: accessMessage.message,
              ),
            ),
          ],
          if (resultMessage != null) ...[
            const SizedBox(height: AppSpacing.m),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
              child: AppCallout(
                key: const ValueKey('hermes-last-result'),
                tone: resultMessage.tone,
                icon: resultMessage.icon,
                message: resultMessage.message,
              ),
            ),
          ],
          LayoutBuilder(
            builder: (context, constraints) {
              final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
              final narrow = constraints.maxWidth < 360 || largeText;
              if (narrow) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SectionHeader(label: l10n.hermesAgents),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.l,
                      ),
                      child: TextButton(
                        key: const ValueKey('hermes-refresh-agents'),
                        onPressed: ready && !busy ? _refresh : null,
                        style: TextButton.styleFrom(
                          minimumSize: const Size(44, 44),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            const Icon(AppIcons.refresh, size: 16),
                            const SizedBox(width: AppSpacing.s),
                            Flexible(
                              child: Text(
                                l10n.hermesRefreshAgents,
                                textAlign: TextAlign.center,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(child: SectionHeader(label: l10n.hermesAgents)),
                  Padding(
                    padding: const EdgeInsetsDirectional.only(
                      end: AppSpacing.l,
                      bottom: AppSpacing.xs,
                    ),
                    child: TextButton.icon(
                      key: const ValueKey('hermes-refresh-agents'),
                      onPressed: ready && !busy ? _refresh : null,
                      icon: const Icon(AppIcons.refresh, size: 16),
                      label: Text(l10n.hermesRefreshAgents),
                      style: TextButton.styleFrom(
                        minimumSize: const Size(44, 44),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: Text(
              _freshnessLabel(context, l10n, state),
              key: const ValueKey('hermes-freshness-label'),
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          if (relayGateways.isEmpty && encryptedIds.isEmpty)
            SettingsCard(
              children: [
                Padding(
                  padding: const EdgeInsets.all(AppSpacing.l),
                  child: Text(
                    !guestWithoutLegacySession &&
                            state.freshness == HermesTopologyFreshness.none
                        ? l10n.hermesRefreshToLoadAgents
                        : l10n.agentsNone,
                    style: AppTypography.controlValue.copyWith(
                      color: context.chroma.textSecondary,
                    ),
                  ),
                ),
              ],
            )
          else ...[
            for (final id in encryptedIds)
              _encryptedAgent(l10n, id, setupOffered),
            for (final gateway in relayGateways)
              KeyedSubtree(
                key: gateway.gatewayId == widget.initialGatewayId
                    ? _initialAgentKey
                    : null,
                child: IconButtonTheme(
                  data: IconButtonThemeData(
                    style: IconButton.styleFrom(
                      minimumSize: const Size(44, 44),
                      visualDensity: VisualDensity.standard,
                    ),
                  ),
                  child: HermesGatewaySection(
                    gateway: gateway,
                    label: labels[gateway.gatewayId] ?? l10n.hermes,
                    freshness: state.freshness,
                    checking: state.checkingRemoteStatus,
                    enabled: ready,
                    busy: busy,

                    replaced:
                        localMigrations?.containsKey(gateway.gatewayId) == true,
                    onRevokeGateway:
                        controller.hasUnreadableStatus(gateway.gatewayId)
                        ? null
                        : () => _revokeGateway(gateway),
                    onRemoveFromDevice:
                        controller.canRemoveFromDevice(gateway.gatewayId)
                        ? () => _removeFromDevice(
                            gateway.gatewayId,
                            labels[gateway.gatewayId] ?? l10n.hermes,
                            'card',
                          )
                        : null,
                    offerEncryption:
                        encrypted != null &&
                        !migrated.contains(gateway.gatewayId) &&
                        localMigrations?.containsKey(gateway.gatewayId) != true,
                  ),
                ),
              ),
          ],
          if (notOnServer.isNotEmpty)
            HermesNotOnServerSection(
              agents: [
                for (final id in notOnServer)
                  (gatewayId: id, label: labels[id] ?? l10n.hermes),
              ],
              onRemove: (agent) =>
                  _removeFromDevice(agent.gatewayId, agent.label, 'section'),
            ),
        ],
      ),
    );
  }

  /// "Remove from this device": local, offline-capable, deletes nothing.
  Future<void> _removeFromDevice(
    String gatewayId,
    String label,
    String entry,
  ) async {
    final controller = ref.read(hermesManagementControllerProvider.notifier);
    final scope = controller.captureDeviceRemovalScope(gatewayId, entry: entry);
    if (scope == null) return;
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showHermesRemoveFromDeviceConfirmation(
      context,
      agent: label,
    );
    final outcome = await controller.removeFromDevice(
      scope,
      confirmed: confirmed && mounted,
    );
    if (!mounted || outcome != HermesDeviceRemovalOutcome.failed) return;
    // The card stays; the controller logged the failure.
    AppFeedback.show(
      context,
      message: l10n.hermesRemoveFromDeviceFailed,
      level: FeedbackLevel.error,
    );
  }

  void _revealInitialAgent() {
    if (!mounted || _revealedInitialAgent) return;
    final target = _initialAgentKey.currentContext;
    if (target != null) {
      _revealedInitialAgent = true;
      Scrollable.ensureVisible(target);
      return;
    }
    // The selected card can be outside the lazy list's first viewport.
    // Advance by viewports until it is built, then use its real position.
    if (!_agentScroll.hasClients) {
      _agentRevealScheduled = false;
      return;
    }
    final position = _agentScroll.position;
    final next = (position.pixels + position.viewportDimension).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) {
      _agentRevealScheduled = false;
      return;
    }
    _agentScroll.jumpTo(next);
    WidgetsBinding.instance.addPostFrameCallback((_) => _revealInitialAgent());
  }

  Widget _encryptedAgent(AppLocalizations l10n, String id, bool setupOffered) {
    final profile = ref.watch(agentProfileProvider(id));
    final name = ref.watch(agentDisplayNamesProvider)[id] ?? profile.label;
    final stateFailure = ref
        .watch(e2eProtocolStateFailureProvider(id))
        .asData
        ?.value;
    if (stateFailure != null && _loggedStateFailures.add(id)) {
      recordHermesProtocolStateFailure(stateFailure);
    } else if (stateFailure == null) {
      _loggedStateFailures.remove(id);
    }
    // Local route discovery already validated this pin. Status evidence must
    // remain observable while another binding holds global startup catch-up;
    // action admission continues to use the runtime's independent fences.
    final reachability = ref.watch(agentReachabilityProvider(id));
    final startupPending =
        !ref.watch(e2eUsableGatewayIdsProvider).contains(id) &&
        ref.watch(hermesE2eRuntimeProvider).isLoading;
    final observed = reachability.asData?.value;
    final connected = startupPending && observed != true ? null : observed;
    final checking = reachability.isLoading || startupPending;
    final status = connected == null
        ? (checking ? 'checking' : 'unknown')
        : (connected ? 'reachable' : 'not_reachable');
    if (_statusProjections[id] != (status, startupPending)) {
      _statusProjections[id] = (status, startupPending);
      recordAgentStatusProjection(
        id,
        state: status,
        startupPending: startupPending,
      );
    }
    final awaitingApproval =
        profile.engine == AgentEngineKind.openclaw &&
        profile.state == AgentProfileState.approvalRequired;
    final selected = widget.initialGatewayId == id;
    if (selected && !_revealedInitialAgent && !_agentRevealScheduled) {
      _agentRevealScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _revealInitialAgent(),
      );
    }
    return AgentIdentityHost(
      key: ValueKey('hermes-e2e-gateway-$id'),
      gatewayId: id,
      child: Column(
        key: selected ? _initialAgentKey : null,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SectionHeader(label: name),
          SettingsCard(
            children: [
              HermesGatewayHead(
                gatewayId: id,
                label: name,
                profile: profile,
                connected: connected,
                errorLabel: stateFailure == null
                    ? null
                    : l10n.error(stateFailure.errorCode),
                statusLabel: connected == null
                    ? (checking ? l10n.checking : l10n.unknown)
                    : (connected ? l10n.connected : l10n.notConnected),
                freshness: HermesTopologyFreshness.none,
                checking: false,
                canRevoke: !ref
                    .watch(agentRemovalControllerProvider)
                    .contains(id),
                onRemoveGateway: () => _removeAgent(id),
              ),
              ...agentChatSettingsRows(id),
              SettingsRow(
                key: ValueKey('hermes-encrypted-mode-$id'),
                icon: AppIcons.lock,
                title: l10n.hermesModeEncryptedTitle,
                subtitle: l10n.hermesModeEncryptedBody,
                subtitleMaxLines: null,
                semanticLabel:
                    '${l10n.hermesModeEncryptedTitle}. '
                    '${l10n.hermesModeEncryptedBody}',
                showChevron: false,
              ),
              if (awaitingApproval)
                OpenClawApprovalNote(requestId: profile.approvalRequestId!),
              if (setupOffered && profile.capabilities.modelAccess)
                _modelAccessRow(l10n, id),
              SettingsRow(
                icon: AppIcons.devices,
                title: l10n.devices,
                subtitle: l10n.e2eAddDevice,
                onTap: () => Navigator.of(context).push<void>(
                  MaterialPageRoute(
                    builder: (_) => E2eDevicesPage(gatewayId: id),
                  ),
                ),
              ),
              if (profile.capabilities.historyImport)
                SettingsRow(
                  key: ValueKey('hermes-import-history-$id'),
                  icon: AppIcons.history,
                  title: l10n.hermesImportRowTitle,
                  subtitle: _historySubtitle(l10n, id),
                  onTap: () => Navigator.of(context).push<void>(
                    MaterialPageRoute(
                      builder: (_) => HermesHistoryImportScreen(gatewayId: id),
                    ),
                  ),
                ),
              if (ref
                      .watch(hermesE2eGatewaysProvider)
                      .asData
                      ?.value[id]?['routing'] ==
                  'hosted')
                SettingsRow(
                  key: ValueKey('hermes-remove-agent-$id'),
                  danger: true,
                  icon: AppIcons.deleteOutline,
                  title: l10n.agentRemoveTitle,
                  showChevron: false,
                  enabled: !ref
                      .watch(agentRemovalControllerProvider)
                      .contains(id),
                  trailing:
                      ref.watch(agentRemovalControllerProvider).contains(id)
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : null,
                  onTap: () => _removeAgent(id),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _removeAgent(String id) async {
    final identity = ref.read(localDataIdentityProvider);
    final controller = ref.read(agentRemovalControllerProvider.notifier);
    final scope = controller.confirmationScope;
    final l10n = AppLocalizations.of(context)!;
    const touchStyle = ButtonStyle(visualDensity: VisualDensity.standard);
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: l10n.agentRemoveConfirmTitle,
        body: Text(l10n.agentRemoveConfirmBodyDevice),
        actions: [
          TextButton(
            style: touchStyle,
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: AppButtonStyles.danger(dialogContext.chroma)
                .copyWith(
                  textStyle: Theme.of(
                    dialogContext,
                  ).filledButtonTheme.style?.textStyle,
                )
                .merge(touchStyle),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.agentWorkspaceFilesRemove),
          ),
        ],
      ),
    );
    if (confirmed != true ||
        !mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        !controller.isCurrentScope(scope) ||
        !identical(
          ref.read(agentRemovalControllerProvider.notifier),
          controller,
        )) {
      return;
    }
    final result = await controller.remove(id);
    if (!mounted ||
        ref.read(localDataIdentityProvider) != identity ||
        !controller.isCurrentScope(scope)) {
      return;
    }
    AppFeedback.show(
      context,
      message: switch (result) {
        AgentRemovalOutcome.removedEverywhere => l10n.agentRemoveSuccess,
        AgentRemovalOutcome.removedHereOnly => l10n.agentRemoveHereOnly,
        AgentRemovalOutcome.finishing => l10n.agentRemoveFinishing,
        AgentRemovalOutcome.unconfirmed => l10n.agentRemoveUnconfirmed,
        AgentRemovalOutcome.failed => l10n.agentRemoveFailed,
      },
      level: switch (result) {
        AgentRemovalOutcome.removedEverywhere => FeedbackLevel.success,
        AgentRemovalOutcome.removedHereOnly => FeedbackLevel.info,
        AgentRemovalOutcome.finishing => FeedbackLevel.info,
        AgentRemovalOutcome.unconfirmed => FeedbackLevel.error,
        AgentRemovalOutcome.failed => FeedbackLevel.error,
      },
    );
  }

  /// First in the agent's card: without a model the agent cannot answer.
  Widget _modelAccessRow(AppLocalizations l10n, String id) {
    final summary = ref.watch(hermesModelAccessSummaryProvider(id));
    final missing = summary is HermesModelAccessMissing;
    return SettingsRow(
      key: ValueKey('hermes-model-access-$id'),
      icon: AppIcons.brain,
      title: l10n.hermesModelAccessTitle,
      subtitle: switch (summary) {
        HermesModelAccessReady(:final provider) => provider,
        HermesModelAccessMissing() => l10n.hermesModelAccessNotSet,
        null => null,
      },
      iconColor: missing ? context.chroma.warning : null,
      onTap: () => Navigator.of(context).push<void>(
        MaterialPageRoute(builder: (_) => HermesModelAccessPage(gatewayId: id)),
      ),
    );
  }

  void _refresh() {
    _refreshAgentReachability();
    unawaited(ref.read(hermesManagementControllerProvider.notifier).refresh());
  }

  void _refreshAgentReachability() {
    for (final id in ref.read(e2eUsableGatewayIdsProvider)) {
      unawaited(ref.read(agentReachabilityControllerProvider(id)).refresh());
    }
  }

  Future<void> _issueEnrollmentCode() async {
    if (_requestingPushPermission) return;
    final controller = ref.read(hermesManagementControllerProvider.notifier);
    final scope = controller.captureConfirmationScope();
    final route = ModalRoute.of(context);
    if (scope == null || route?.isCurrent != true) return;
    final permissionGeneration = _permissionGeneration;
    var pendingPermission = true;
    void checkRenderedOwner(Duration _) {
      if (!pendingPermission || !mounted) return;
      if (route?.isCurrent != true) _permissionGeneration++;
      WidgetsBinding.instance.addPostFrameCallback(checkRenderedOwner);
    }

    WidgetsBinding.instance.addPostFrameCallback(checkRenderedOwner);
    bool current() =>
        permissionGeneration == _permissionGeneration &&
        _confirmationIsCurrent(controller, scope) &&
        route!.isCurrent &&
        (WidgetsBinding.instance.lifecycleState == null ||
            WidgetsBinding.instance.lifecycleState ==
                AppLifecycleState.resumed);
    _requestingPushPermission = true;
    bool permissionOwnerCurrent;
    try {
      permissionOwnerCurrent = await controller.requestPushAuthorization(
        scope: scope,
        isCurrent: current,
      );
    } finally {
      pendingPermission = false;
      _requestingPushPermission = false;
    }
    if (!mounted || !permissionOwnerCurrent || !current()) return;
    final state = ref.read(hermesManagementControllerProvider);
    // The relay derives a gateway id from the enrollment token, so a second
    // code always means a second agent. Skip confirmation only when a current
    // complete read reports zero gateways and there are no visible agents.
    if (state.gateways.isEmpty && state.hasConfirmedEmptyGatewayList) {
      unawaited(controller.issueEnrollmentCode());
      return;
    }
    final confirmationScope = controller.captureConfirmationScope();
    if (confirmationScope == null) return;
    // Stricter than the dialog gate itself because revoking is destructive and
    // irreversible: it may only be suggested on a point-in-time remote
    // observation that positively says "disconnected". More than one agent
    // also makes "which one?" ambiguous.
    final removable =
        state.gateways.length == 1 &&
            controller.isFreshlyDisconnected(state.gateways.single.gatewayId) &&
            !state.checkingRemoteStatus
        ? state.gateways.single
        : null;
    final choice = await showHermesEnrollDuplicateConfirmation(
      context,
      offerRemoveDisconnected: removable != null,
    );
    if (!_confirmationIsCurrent(controller, confirmationScope)) return;
    switch (choice) {
      case HermesEnrollDuplicateChoice.cancel:
        return;
      case HermesEnrollDuplicateChoice.createNew:
        unawaited(controller.issueEnrollmentCode());
      case HermesEnrollDuplicateChoice.removeDisconnected:
        if (removable == null) return;
        await _revokeGateway(removable, requireDisconnected: true);
    }
  }

  Future<void> _revokeGateway(
    HermesManagementGatewayRow gateway, {
    bool requireDisconnected = false,
  }) async {
    final controller = ref.read(hermesManagementControllerProvider.notifier);
    bool canRevoke() =>
        !controller.hasUnreadableStatus(gateway.gatewayId) &&
        (!requireDisconnected ||
            controller.isFreshlyDisconnected(gateway.gatewayId));
    if (!canRevoke()) return;
    final confirmationScope = controller.captureConfirmationScope();
    if (confirmationScope == null) return;
    final confirmed = await showHermesRevokeGatewayConfirmation(
      context,
      agent:
          ref.read(agentDisplayNamesProvider)[gateway.gatewayId] ??
          buildHermesGatewayLabels(
            AppLocalizations.of(context)!,
            ref
                .read(hermesManagementControllerProvider)
                .gateways
                .map((g) => g.gatewayId)
                .toList(),
          )[gateway.gatewayId] ??
          AppLocalizations.of(context)!.hermes,
    );
    if (!confirmed ||
        !_confirmationIsCurrent(controller, confirmationScope) ||
        !canRevoke()) {
      return;
    }
    final migration =
        ref
            .read(hermesMigrationsProvider)
            .asData
            ?.value
            .containsKey(gateway.gatewayId) ==
        true;
    final result = await controller.revokeGateway(gateway.gatewayId);
    if (migration && _confirmationIsCurrent(controller, confirmationScope)) {
      final removed = switch (result.outcome) {
        HermesManagementOutcome.applied ||
        HermesManagementOutcome.appliedRefreshPending ||
        HermesManagementOutcome.alreadyAbsent => true,
        _ => false,
      };
      recordHermesMigrationRemoval(
        removed ? 'removed' : result.outcome.name,
        source: 'management',
      );
    }
  }

  bool _confirmationIsCurrent(
    HermesManagementController controller,
    Object confirmationScope,
  ) {
    if (!mounted) return false;
    final current = ref.read(hermesManagementControllerProvider.notifier);
    return identical(current, controller) &&
        controller.isConfirmationScopeCurrent(confirmationScope);
  }
}

Map<String, String> buildHermesGatewayLabels(
  AppLocalizations l10n,
  List<String> gatewayIds,
) {
  if (gatewayIds.length <= 1) {
    return {for (final gatewayId in gatewayIds) gatewayId: l10n.hermes};
  }
  return {
    for (final gatewayId in gatewayIds)
      gatewayId:
          '${l10n.hermes} · …${_shortestUniqueSuffix(gatewayId, gatewayIds)}',
  };
}

String _shortestUniqueSuffix(String gatewayId, List<String> gatewayIds) {
  for (var width = 1; width <= gatewayId.length; width++) {
    final suffix = gatewayId.substring(gatewayId.length - width);
    final unique =
        gatewayIds.where((candidate) => candidate.endsWith(suffix)).length == 1;
    if (unique) return suffix;
  }
  return gatewayId;
}

HermesManagementNotice? _accessMessage(
  AppLocalizations l10n,
  HermesManagementState state,
) {
  return switch (state.access) {
    HermesManagementAccess.ready => null,
    HermesManagementAccess.unconfigured => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.warningAmberOutlined,
      message: l10n.hermesRelayUnconfigured,
    ),
    HermesManagementAccess.backendUnavailable => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.cloudOff,
      message: l10n.hermesProblemUnavailable,
    ),
    HermesManagementAccess.signedOut => HermesManagementNotice(
      tone: CalloutTone.info,
      icon: AppIcons.accountCircle,
      message: l10n.hermesProblemSignIn,
    ),
    HermesManagementAccess.partitionPreparing => HermesManagementNotice(
      tone: CalloutTone.info,
      icon: AppIcons.history,
      message: l10n.hermesLocalDataPreparing,
    ),
    HermesManagementAccess.partitionBlocked ||
    HermesManagementAccess.departureFenced => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.lockOutline,
      message: l10n.hermesAccountChangeBlocked,
    ),
    HermesManagementAccess.accountDeleting => HermesManagementNotice(
      tone: CalloutTone.error,
      icon: AppIcons.deleteForever,
      message: l10n.hermesAccountDeleting,
    ),
    HermesManagementAccess.offline => HermesManagementNotice(
      tone: CalloutTone.warning,
      icon: AppIcons.cloudOff,
      message: state.freshness == HermesTopologyFreshness.none
          ? l10n.hermesOfflineNoCache
          : l10n.hermesOfflineLastSaved,
    ),
  };
}

String _freshnessLabel(
  BuildContext context,
  AppLocalizations l10n,
  HermesManagementState state,
) {
  final observedAt = state.lastSuccessfulRemoteObservationTime;
  return switch (state.freshness) {
    HermesTopologyFreshness.none => l10n.hermesNotRefreshed,
    HermesTopologyFreshness.coldLocal => l10n.hermesColdLocalData,
    HermesTopologyFreshness.freshRemote =>
      observedAt == null
          ? l10n.hermesNotRefreshed
          : l10n.hermesFreshObservation(_formatDateTime(context, observedAt)),
    HermesTopologyFreshness.lastKnownRemote =>
      observedAt == null
          ? l10n.hermesNotRefreshed
          : l10n.hermesLastKnownObservation(
              _formatDateTime(context, observedAt),
            ),
  };
}

String _formatDateTime(BuildContext context, DateTime value) {
  final local = value.toLocal();
  final material = MaterialLocalizations.of(context);
  return '${material.formatMediumDate(local)} '
      '${material.formatTimeOfDay(TimeOfDay.fromDateTime(local))}';
}
