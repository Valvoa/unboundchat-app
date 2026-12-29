// SPDX-License-Identifier: MIT
part of '../agent_run_timeline.dart';

class AgentPermissionRequestRow extends ConsumerStatefulWidget {
  const AgentPermissionRequestRow({
    super.key,
    required this.runId,
    required this.request,
    this.conversationId,
    this.onDecision,
  });

  final int runId;
  final AgentPermissionRequest request;

  /// The run's chat. "Permissions…" opens that chat's autonomy sheet; runs
  /// without a chat fall back to the Agent Mode defaults.
  final int? conversationId;

  /// Optional exact-request decision path; false leaves the request pending.
  final Future<bool> Function(bool allow)? onDecision;

  @override
  ConsumerState<AgentPermissionRequestRow> createState() =>
      _AgentPermissionRequestRowState();
}

class _AgentPermissionRequestRowState
    extends ConsumerState<AgentPermissionRequestRow> {
  final _approveAnchor = GlobalKey();
  final _trustAnchor = GlobalKey();
  PermissionRequestDecision? _decision;
  bool _showDetails = false;
  int _requestGeneration = 0;

  @override
  void didUpdateWidget(covariant AgentPermissionRequestRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.request;
    final current = widget.request;
    if (oldWidget.runId != widget.runId ||
        previous.category != current.category ||
        previous.capabilityName != current.capabilityName ||
        previous.scope != current.scope ||
        previous.requestedAt != current.requestedAt) {
      _requestGeneration++;
      _decision = null;
      _showDetails = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final request = widget.request;
    final conversationId = widget.conversationId;
    final scope = request.scope;
    final egressApproval =
        scope != null && RegExp(r'^[0-9a-f]{64}$').hasMatch(scope);
    final preview = egressApproval ? _egressPreview(ref, scope) : null;
    final pageRead = preview?['pageRead'] == true;
    final pageReadTask =
        pageRead &&
        preview?['semiAutonomous'] == true &&
        preview?['pageReadTaskScope'] is String;
    final destination = _approvalDestination(preview?['destination']);
    // Only a URL approval whose address the model built itself says so;
    // payload approvals never do. The sentence then carries the address, so
    // the card shows it once.
    final modelBuiltDestination =
        request.category == AgentPermissionCategory.urlFetch &&
        preview?['urlProvenance'] == agentUrlProvenanceModelBuilt &&
        destination != null;
    final sshTargetId =
        request.category == AgentPermissionCategory.sshAccess &&
            preview?['targetId'] is String
        ? preview!['targetId'] as String
        : null;
    final sshTarget = sshTargetId == null || conversationId == null
        ? null
        : ref
              .watch(
                agentSshApprovalTargetProvider((conversationId, sshTargetId)),
              )
              .value;
    final canTrust =
        widget.onDecision == null &&
        sshTarget != null &&
        scope != null &&
        preview?['semiAutonomous'] == true;
    // A long payload is previewed truncated with its full byte count
    // and approval still binds to the digest of all of it.
    final canAllow =
        (!egressApproval || preview != null) &&
        (sshTargetId == null || sshTarget != null);
    return Semantics(
      container: true,
      liveRegion: true,
      label: _decision == null
          ? (scope == null || egressApproval
                ? l10n.agentPermissionWaitingForConfirmation
                : '${l10n.agentPermissionWaitingForConfirmation}. $scope')
          : (_decision == PermissionRequestDecision.approved
                ? l10n.agentPermissionGrantedStatus
                : l10n.agentPermissionDeniedStatus),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          PermissionRequestCard(
            icon: AppIcons.shieldAlert,
            tone: AgentWorkbenchTone.attention,
            openRail: true,
            decision: _decision,
            margin: const EdgeInsetsDirectional.fromSTEB(
              12,
              AppSpacing.s,
              12,
              0,
            ),
            badge: switch (_decision) {
              PermissionRequestDecision.approved =>
                l10n.agentPermissionGrantedStatus,
              PermissionRequestDecision.denied =>
                l10n.agentPermissionDeniedStatus,
              null => l10n.agentPermissionWaitingForConfirmation,
            },
            title: pageRead
                ? l10n.agentPermissionReadPage
                : _categoryLabel(l10n, request.category),
            description: Text(
              modelBuiltDestination
                  ? '${l10n.agentAutonomyUrlWritten} $destination'
                  : destination ?? _categoryDescription(l10n, request.category),
            ),
            detail: scope == null
                ? null
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (preview != null) ...[
                        if (sshTargetId != null) ...[
                          Text(
                            l10n.agentExternalActionTargetLabel(
                              sshTarget?.label ?? sshTargetId,
                            ),
                            style: AppTypography.mono.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          if (sshTarget != null)
                            Text(
                              '${l10n.sshUsername}: ${sshTarget.username}',
                              style: AppTypography.mono.copyWith(
                                color: context.chroma.textPrimary,
                              ),
                            ),
                          Text(l10n.sshRunsOnYourPc),
                        ],
                        Semantics(
                          expanded: _showDetails,
                          child: TextButton(
                            key: const ValueKey('agent.permission.details'),
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, 44),
                            ),
                            onPressed: () =>
                                setState(() => _showDetails = !_showDetails),
                            child: Text(l10n.markdownDetailsDefaultSummary),
                          ),
                        ),
                        if (_showDetails) ...[
                          Text(
                            l10n.agentExternalActionTargetLabel(
                              preview['destination'] as String,
                            ),
                            style: AppTypography.mono.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          Text(
                            l10n.agentExternalActionTypeLabel(
                              preview['action'] as String,
                            ),
                            style: AppTypography.mono.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          SelectableText(
                            l10n.agentExternalActionPayloadLabel(
                              preview['payload'] as String,
                            ),
                            style: AppTypography.mono.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          Text(
                            l10n.agentRunHistoryQueryBytes(
                              preview['bytes'] as int,
                            ),
                            style: AppTypography.badge,
                          ),
                          if (preview['truncated'] == true)
                            Text(l10n.agentArtifactsPreviewTruncated),
                        ],
                      ] else if (egressApproval) ...[
                        Text(l10n.agentWorkspaceFilesPreviewUnavailable),
                      ] else ...[
                        Text(
                          scope,
                          style: AppTypography.mono.copyWith(
                            color: context.chroma.textPrimary,
                          ),
                        ),
                      ],
                    ],
                  ),
            actions: _decision != null
                ? const []
                : [
                    PermissionRequestAction(
                      anchorKey: _approveAnchor,
                      key: ValueKey(
                        '${ScenarioKeys.agentPermissionAllowButtonPrefix}.'
                        '${request.category.jsonName}',
                      ),
                      label: pageReadTask
                          ? l10n.agentPermissionAllowPageReadsForTask
                          : l10n.agentPermissionAllowForTask,
                      icon: AppIcons.check,
                      style: PermissionRequestActionStyle.primary,
                      onPressed: canAllow ? _allow : null,
                    ),
                    PermissionRequestAction(
                      key: ValueKey(
                        '${ScenarioKeys.agentPermissionDenyButtonPrefix}.'
                        '${request.category.jsonName}',
                      ),
                      label: l10n.agentPermissionDeny,
                      icon: AppIcons.close,
                      style: PermissionRequestActionStyle.danger,
                      onPressed: _deny,
                    ),
                    if (canTrust)
                      PermissionRequestAction(
                        anchorKey: _trustAnchor,
                        key: const ValueKey(
                          'agent.permission.ssh.allowForChat',
                        ),
                        label: l10n.sshAllowForChat(sshTarget.label),
                        icon: AppIcons.check,
                        onPressed: canAllow
                            ? () => _allowForChat(conversationId!, scope)
                            : null,
                      ),
                  ],
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 12),
            child: TextButton(
              key: ValueKey(
                'agent.permission.openAutonomy.${request.category.jsonName}',
              ),
              style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
              onPressed: () {
                final chatId = conversationId;
                if (chatId != null) {
                  showAgentAutonomySheet(context, conversationId: chatId);
                  return;
                }
                Navigator.push(
                  context,
                  platformPageRoute(
                    builder: (_) => const DesktopSettingsShell(
                      initialCategory: SettingsCategory.chat,
                    ),
                  ),
                );
              },
              child: Text('${l10n.agenticChatsPermissionsTitle}…'),
            ),
          ),
        ],
      ),
    );
  }

  String? _approvalDestination(Object? value) {
    if (value is! String) return null;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !const ['http', 'https'].contains(uri.scheme) ||
        uri.host.isEmpty) {
      return null;
    }
    final readable = _readableUrlPath(uri.path);
    final runes = readable.runes;
    final path = runes.length > 64
        ? '${String.fromCharCodes(runes.take(64))}…'
        : readable;
    // Query strings and credentials belong only in the explicit details.
    return '${uri.host}${uri.hasPort ? ':${uri.port}' : ''}$path';
  }

  Map<String, Object?>? _egressPreview(WidgetRef ref, String scope) {
    final detail = ref.watch(agentRunDetailProvider(widget.runId)).value;
    final raw = detail?.run.metadata;
    if (raw == null) return null;
    try {
      final metadata = jsonDecode(raw);
      if (metadata is! Map) return null;
      final preview = metadata['agentEgressApprovalPreview'];
      if (preview is! Map ||
          preview['scope'] != scope ||
          preview['destination'] is! String ||
          preview['action'] is! String ||
          preview['payload'] is! String ||
          preview['bytes'] is! int ||
          preview['truncated'] is! bool) {
        return null;
      }
      return {
        ...preview.cast<String, Object?>(),
        'semiAutonomous':
            AgentPermissionState.fromRunMetadata(
              metadata.cast<String, dynamic>(),
            ).autonomy ==
            AgentAutonomyMode.semiAutonomous,
      };
    } on FormatException {
      // The row displays an unavailable preview and disables approval.
      return null;
    }
  }

  Future<void> _allow() async {
    final generation = _requestGeneration;
    final context = this.context;
    final effectContext = Navigator.maybeOf(context)?.context ?? context;
    final render = _approveAnchor.currentContext?.findRenderObject();
    final origin = render is RenderBox && render.hasSize
        ? render.localToGlobal(render.size.center(Offset.zero))
        : null;
    final decide = widget.onDecision;
    if (decide != null) {
      if (!await decide(true)) return;
    } else {
      await ref
          .read(agentRunPermissionActionsProvider)
          .allowOnceForRun(
            runId: widget.runId,
            category: widget.request.category,
            scope: widget.request.scope,
          );
    }
    // The host may reuse this row for another exact request while awaiting.
    if (!mounted || generation != _requestGeneration) return;
    setState(() => _decision = PermissionRequestDecision.approved);
    if (effectContext.mounted && origin != null) {
      PixelFx.burst(effectContext, origin, PixelBurst.approved);
    }
  }

  Future<void> _allowForChat(int conversationId, String scope) async {
    final generation = _requestGeneration;
    final effectContext = Navigator.maybeOf(context)?.context ?? context;
    final render = _trustAnchor.currentContext?.findRenderObject();
    final origin = render is RenderBox && render.hasSize
        ? render.localToGlobal(render.size.center(Offset.zero))
        : null;
    await ref
        .read(agentRunPermissionActionsProvider)
        .allowSshTargetForChat(
          runId: widget.runId,
          conversationId: conversationId,
          scope: scope,
        );
    // The host may reuse this row for another exact request while awaiting.
    if (!mounted || generation != _requestGeneration) return;
    setState(() => _decision = PermissionRequestDecision.approved);
    if (effectContext.mounted && origin != null) {
      PixelFx.burst(effectContext, origin, PixelBurst.approved);
    }
  }

  Future<void> _deny() async {
    final generation = _requestGeneration;
    final decide = widget.onDecision;
    if (decide != null) {
      if (!await decide(false)) return;
    } else {
      await ref
          .read(agentRunPermissionActionsProvider)
          .denyForRun(
            runId: widget.runId,
            category: widget.request.category,
            scope: widget.request.scope,
          );
    }
    if (!mounted || generation != _requestGeneration) return;
    setState(() => _decision = PermissionRequestDecision.denied);
  }
}

class AgentExternalActionDraftRow extends ConsumerWidget {
  const AgentExternalActionDraftRow({
    super.key,
    required this.runId,
    required this.draft,
  });

  final int runId;
  final AgentExternalActionDraft draft;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final statusLabel = agentExternalActionStatusLabel(l10n, draft.status);
    final visual = _externalActionVisual(context, draft.status);
    final isGmailEmailAction = _isGmailEmailAction(draft.actionType);
    final isCalendarAction = _isCalendarExternalAction(draft.actionType);
    final hasBrowserSubmitContext = _hasBrowserSubmitContext(draft);
    final uploadFileName = _uploadReviewValue(draft.context, 'name');
    final uploadOrigin = _uploadReviewValue(draft.context, 'origin');
    final isBrowserUpload =
        draft.actionType == AgentExternalActionType.browserSubmit &&
        draft.context['operation'] == 'upload';
    final actionLabel = isBrowserUpload
        ? l10n.runtimeHomeUpload
        : agentExternalActionTypeLabel(l10n, draft.actionType);
    final hasUploadPreview = uploadFileName != null && uploadOrigin != null;
    final isInstructionFile =
        draft.actionType == AgentExternalActionType.instructionFileWrite;
    final gmailPreview = isGmailEmailAction
        ? ref.watch(
            agentEmailProviderDraftPreviewProvider(
              AgentEmailProviderDraftPreviewRequest(
                runId: runId,
                draftId: draft.id,
                operationBindingHash: draft.operationBindingHash,
                actionType: draft.actionType,
              ),
            ),
          )
        : null;
    final calendarPreview = isCalendarAction
        ? ref.watch(
            agentCalendarProviderActionPreviewProvider(
              AgentCalendarProviderActionPreviewRequest(
                runId: runId,
                draftId: draft.id,
                operationBindingHash: draft.operationBindingHash,
                actionType: draft.actionType,
                context: draft.context,
              ),
            ),
          )
        : null;
    final canConfirm =
        (!isBrowserUpload || hasUploadPreview) &&
        (!isGmailEmailAction ||
            (gmailPreview?.maybeWhen(
                  data: (preview) => preview.canConfirm,
                  orElse: () => false,
                ) ??
                false)) &&
        (!isCalendarAction ||
            (calendarPreview?.maybeWhen(
                  data: (preview) => preview.canConfirm,
                  orElse: () => false,
                ) ??
                false));
    return Semantics(
      key: ValueKey('${ScenarioKeys.agentExternalActionRowPrefix}.${draft.id}'),
      container: true,
      liveRegion: draft.status == AgentExternalActionDraftStatus.pending,
      label:
          '${l10n.agentExternalActionReviewTitle}. '
          '$actionLabel. $statusLabel.',
      child: AgentWorkbenchSurface(
        tone: switch (draft.status) {
          AgentExternalActionDraftStatus.pending ||
          AgentExternalActionDraftStatus.executing ||
          AgentExternalActionDraftStatus.outcomeUnknown =>
            AgentWorkbenchTone.attention,
          AgentExternalActionDraftStatus.confirmed ||
          AgentExternalActionDraftStatus.executed => AgentWorkbenchTone.success,
          AgentExternalActionDraftStatus.rejected ||
          AgentExternalActionDraftStatus.expired => AgentWorkbenchTone.danger,
        },
        margin: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
        padding: const EdgeInsets.all(AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    _externalActionIcon(draft.actionType),
                    size: 15,
                    color: visual.color,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        l10n.agentExternalActionReviewTitle,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: visual.color,
                        ),
                      ),
                      _StatusChip(
                        label: statusLabel,
                        visual: visual,
                        compact: true,
                      ),
                      _PillText(
                        label: agentExternalActionRiskLabel(
                          l10n,
                          draft.riskLevel,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            if (isInstructionFile)
              _InstructionFileDraftNotice(files: draft.targetSummary)
            else
              Text(
                l10n.agentExternalActionReviewDescription,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  color: context.chroma.textSecondary,
                  height: 1.35,
                ),
              ),
            const SizedBox(height: AppSpacing.s),
            if (_isDriveExternalAction(draft.actionType))
              _ExternalActionSummaryLine(
                label: l10n.agentExternalActionDriveWritePolicy,
              ),
            if (draft.isPending && draft.repeatsUnknownEmailSend)
              const _EmailSendRepeatQuestion(),
            if (isGmailEmailAction)
              _GmailDraftPreviewSection(preview: gmailPreview!, draft: draft),
            if (isCalendarAction)
              _CalendarActionPreviewSection(
                preview: calendarPreview!,
                actionType: draft.actionType,
              ),
            _ExternalActionSummaryLine(
              label: l10n.agentExternalActionProviderLabel(draft.provider),
            ),
            _ExternalActionSummaryLine(
              label: l10n.agentExternalActionTypeLabel(actionLabel),
            ),
            if (isBrowserUpload && hasUploadPreview) ...[
              // Both disclosure facts must remain readable before confirmation,
              // even when a long file name would crowd the destination out.
              _ExternalActionSummaryLine(
                label: l10n.agentExternalActionTargetLabel(uploadOrigin),
                essential: true,
              ),
              _ExternalActionSummaryLine(
                label: l10n.agentBrowserUploadFileNameLabel(uploadFileName),
                essential: true,
              ),
              _ExternalActionSummaryLine(
                label: l10n.agentExternalActionPayloadLabel(
                  draft.sanitizedPayloadSummary,
                ),
              ),
            ] else if (isBrowserUpload)
              _ExternalActionSummaryLine(
                label: l10n.agentWorkspaceFilesPreviewUnavailable,
                essential: true,
              )
            else if (hasBrowserSubmitContext)
              _BrowserSubmitPreviewSection(draft: draft)
            else if (!isGmailEmailAction &&
                !isCalendarAction &&
                !isInstructionFile) ...[
              _ExternalActionSummaryLine(
                label: l10n.agentExternalActionTargetLabel(draft.targetSummary),
              ),
              _ExternalActionSummaryLine(
                label: l10n.agentExternalActionPayloadLabel(
                  draft.sanitizedPayloadSummary,
                ),
              ),
            ],
            _ExternalActionSummaryLine(
              label: l10n.agentExternalActionExpiresLabel(
                _formatDateTime(context, draft.expiresAt),
              ),
            ),
            if (draft.status == AgentExternalActionDraftStatus.pending) ...[
              const SizedBox(height: AppSpacing.s),
              Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.xs,
                children: [
                  Semantics(
                    button: true,
                    label: l10n.agentExternalActionConfirm,
                    child: FilledButton.icon(
                      key: ValueKey(
                        '${ScenarioKeys.agentExternalActionConfirmButtonPrefix}'
                        '.${draft.id}',
                      ),
                      onPressed: canConfirm ? () => _confirm(ref) : null,
                      icon: const Icon(AppIcons.check, size: 14),
                      label: Text(l10n.agentExternalActionConfirm),
                      style: FilledButton.styleFrom(
                        textStyle: Theme.of(context).textTheme.labelLarge,
                        backgroundColor: context.chroma.accent,
                        foregroundColor: context.chroma.onAccent,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        minimumSize: const Size(0, 44),
                        visualDensity: VisualDensity.standard,
                      ),
                    ),
                  ),
                  Semantics(
                    button: true,
                    label: l10n.agentExternalActionReject,
                    child: OutlinedButton.icon(
                      key: ValueKey(
                        '${ScenarioKeys.agentExternalActionRejectButtonPrefix}'
                        '.${draft.id}',
                      ),
                      onPressed: () => _reject(ref),
                      icon: const Icon(AppIcons.close, size: 14),
                      label: Text(l10n.agentExternalActionReject),
                      style: OutlinedButton.styleFrom(
                        textStyle: Theme.of(context).textTheme.labelLarge,
                        foregroundColor: context.chroma.danger,
                        side: BorderSide(
                          color: context.chroma.danger.withValues(alpha: 0.45),
                        ),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        minimumSize: const Size(0, 44),
                        visualDensity: VisualDensity.standard,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _confirm(WidgetRef ref) {
    return ref
        .read(agentRunExternalActionActionsProvider)
        .confirmDraft(runId: runId, draft: draft);
  }

  Future<void> _reject(WidgetRef ref) {
    return ref
        .read(agentRunExternalActionActionsProvider)
        .rejectDraft(runId: runId, draftId: draft.id);
  }
}

/// A repeated email that was not sent because nobody confirmed it in time.
/// Shown after the run ended, so it only informs and offers no action.
class AgentUnansweredEmailSendCard extends ConsumerWidget {
  const AgentUnansweredEmailSendCard({
    super.key,
    required this.runId,
    required this.draft,
  });

  final int runId;
  final AgentExternalActionDraft draft;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final color = context.chroma.warning;
    final preview = ref.watch(
      agentEmailProviderDraftPreviewProvider(
        AgentEmailProviderDraftPreviewRequest(
          runId: runId,
          draftId: draft.id,
          operationBindingHash: draft.operationBindingHash,
          actionType: draft.actionType,
        ),
      ),
    );
    return Semantics(
      key: ValueKey('${ScenarioKeys.agentExternalActionRowPrefix}.${draft.id}'),
      container: true,
      child: AgentWorkbenchSurface(
        tone: AgentWorkbenchTone.attention,
        margin: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
        padding: const EdgeInsets.all(AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(AppIcons.emailOutlined, size: 15, color: color),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        l10n.agentExternalActionTypeEmailSend,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: color,
                        ),
                      ),
                      _StatusChip(
                        label: l10n.agentExternalActionExpiredStatus,
                        visual: _StatusVisual(
                          icon: AppIcons.hourglass,
                          color: color,
                        ),
                        compact: true,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.s),
            _ExternalActionSummaryLine(
              label: l10n.agentEmailSendNotAnswered,
              essential: true,
            ),
            const SizedBox(height: AppSpacing.s),
            _GmailDraftPreviewSection(
              preview: preview,
              draft: draft,
              fullFacts: true,
            ),
          ],
        ),
      ),
    );
  }
}

/// D12: the agent wants to write SOUL.md, AGENTS.md or another instruction
/// file. The draft is critical and always asks, so the card says plainly
/// what is at stake instead of the generic external-action copy.
class _InstructionFileDraftNotice extends StatelessWidget {
  const _InstructionFileDraftNotice({required this.files});

  final String files;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l10n.runtimeActivityInstructionDraftTitle,
          style: AppTypography.controlLabel.copyWith(
            color: context.chroma.textPrimary,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          l10n.runtimeActivityInstructionDraftBody(files),
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
      ],
    );
  }
}

class AgentBrowserRecoveryCard extends ConsumerWidget {
  const AgentBrowserRecoveryCard({
    super.key,
    required this.runSyncId,
    required this.recovery,
    this.runId,
  });

  final String runSyncId;
  final AgentBrowserRecovery recovery;

  /// The run's local id. With it, a sign-in or check pause can open the live
  /// browser panel; without a live session only "I'm done" is offered.
  final int? runId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final title = agentBrowserRecoveryTitle(l10n, recovery);
    final description = _browserRecoveryDescription(l10n, recovery);
    final reason = _browserRecoveryReasonLabel(l10n, recovery.reason);
    final keySuffix = _browserRecoveryKeySuffix(recovery);
    return Semantics(
      key: ValueKey('${ScenarioKeys.agentBrowserRecoveryRowPrefix}.$keySuffix'),
      container: true,
      liveRegion: recovery.isPending,
      label: l10n.agentBrowserRecoverySemantic(title),
      child: AgentWorkbenchSurface(
        tone: AgentWorkbenchTone.attention,
        margin: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
        padding: const EdgeInsets.all(AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    _browserRecoveryIcon(recovery),
                    size: 15,
                    color: context.chroma.warning,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: context.chroma.warning,
                        ),
                      ),
                      _StatusChip(
                        label: reason,
                        visual: _StatusVisual(
                          icon: AppIcons.hourglass,
                          color: context.chroma.warning,
                        ),
                        compact: true,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              description,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textSecondary,
                height: 1.35,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            if (recovery.host != null)
              _ExternalActionSummaryLine(
                label: l10n.agentBrowserRecoveryHostLabel(recovery.host!),
              ),
            if (recovery.path != null)
              _ExternalActionSummaryLine(
                label: l10n.agentBrowserRecoveryPathLabel(recovery.path!),
              ),
            if (recovery.targetCount != null)
              _ExternalActionSummaryLine(
                label: l10n.agentBrowserRecoveryTargetCountLabel(
                  recovery.targetCount!,
                ),
              ),
            const SizedBox(height: AppSpacing.s),
            Wrap(
              spacing: AppSpacing.s,
              runSpacing: AppSpacing.xs,
              children: _browserRecoveryActions(context, ref, keySuffix),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _browserRecoveryActions(
    BuildContext context,
    WidgetRef ref,
    String keySuffix,
  ) {
    if (recovery.action == AgentBrowserRecoveryAction.openBrowser) {
      return _openBrowserActions(context, ref, keySuffix);
    }
    return [_browserRecoveryAction(context, ref, keySuffix)];
  }

  /// "Open browser" opens the live panel in takeover; "I'm done" resumes the
  /// run, which hands the browser back to the agent.
  List<Widget> _openBrowserActions(
    BuildContext context,
    WidgetRef ref,
    String keySuffix,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final id = runId;
    final live = id == null
        ? null
        : ref.watch(agentBrowserLiveStateProvider(id)).value;
    final hasBrowser =
        live != null &&
        (recovery.sessionId == null || recovery.sessionId == live.sessionId);
    void done() => unawaited(
      _submitBrowserRecovery(
        context,
        ref,
        agentBrowserRecoveryCompletionFeedback(recovery),
      ),
    );
    final doneKey = ValueKey(
      '${ScenarioKeys.agentBrowserRecoveryCompleteButtonPrefix}.$keySuffix',
    );
    if (!hasBrowser) {
      return [
        Semantics(
          button: true,
          label: l10n.agentBrowserRecoveryCompletedAction,
          child: FilledButton.icon(
            key: doneKey,
            onPressed: done,
            icon: const Icon(AppIcons.check, size: 14),
            label: Text(l10n.agentBrowserRecoveryCompletedAction),
            style: _filledRecoveryButtonStyle(context),
          ),
        ),
      ];
    }
    return [
      Semantics(
        button: true,
        label: l10n.agentBrowserRecoveryOpenBrowserAction,
        child: FilledButton.icon(
          key: ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryOpenBrowserButtonPrefix}'
            '.$keySuffix',
          ),
          onPressed: () => unawaited(
            showAgentBrowserLivePanel(
              context: context,
              runSyncId: runSyncId,
              runId: id!,
            ),
          ),
          icon: const Icon(AppIcons.language, size: 14),
          label: Text(l10n.agentBrowserRecoveryOpenBrowserAction),
          style: _filledRecoveryButtonStyle(context),
        ),
      ),
      Semantics(
        button: true,
        label: l10n.agentBrowserRecoveryCompletedAction,
        child: OutlinedButton.icon(
          key: doneKey,
          onPressed: done,
          icon: const Icon(AppIcons.check, size: 14),
          label: Text(l10n.agentBrowserRecoveryCompletedAction),
          style: OutlinedButton.styleFrom(
            foregroundColor: context.chroma.textPrimary,
            side: BorderSide(color: context.chroma.borderStrong),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            minimumSize: const Size(0, 44),
            visualDensity: VisualDensity.standard,
          ),
        ),
      ),
    ];
  }

  Widget _browserRecoveryAction(
    BuildContext context,
    WidgetRef ref,
    String keySuffix,
  ) {
    final l10n = AppLocalizations.of(context)!;
    return switch (recovery.action) {
      // Handled by [_openBrowserActions]; kept exhaustive for the switch.
      AgentBrowserRecoveryAction.openBrowser => const SizedBox.shrink(),
      AgentBrowserRecoveryAction.chooseTarget => Semantics(
        button: true,
        label: l10n.agentBrowserRecoveryChooseTargetAction,
        child: FilledButton.icon(
          key: ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryInputButtonPrefix}.$keySuffix',
          ),
          onPressed: () => _showAndSubmitInput(
            context,
            ref,
            title: l10n.agentBrowserRecoveryChooseTargetTitle,
            hint: l10n.agentBrowserRecoveryTargetHint,
            prefix: 'Browser target direction',
          ),
          icon: const Icon(AppIcons.search, size: 14),
          label: Text(l10n.agentBrowserRecoveryChooseTargetAction),
          style: _filledRecoveryButtonStyle(context),
        ),
      ),
      AgentBrowserRecoveryAction.attachMissingInfo => Semantics(
        button: true,
        label: l10n.agentBrowserRecoverySendInfoAction,
        child: FilledButton.icon(
          key: ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryInputButtonPrefix}.$keySuffix',
          ),
          onPressed: () => _showAndSubmitInput(
            context,
            ref,
            title: l10n.agentBrowserRecoveryMissingInfoTitle,
            hint: l10n.agentBrowserRecoveryInfoHint,
            prefix: 'Additional non-secret browser task information',
          ),
          icon: const Icon(AppIcons.send, size: 14),
          label: Text(l10n.agentBrowserRecoverySendInfoAction),
          style: _filledRecoveryButtonStyle(context),
        ),
      ),
      AgentBrowserRecoveryAction.tryHttpFetchFallback => Semantics(
        button: true,
        label: l10n.agentBrowserRecoveryTryHttpFetchAction,
        child: OutlinedButton.icon(
          key: ValueKey(
            '${ScenarioKeys.agentBrowserRecoveryFallbackButtonPrefix}'
            '.$keySuffix',
          ),
          onPressed: () => _submitBrowserRecovery(
            context,
            ref,
            'Try the HTTP fetch fallback for the sanitized public URL instead '
            'of the browser session.',
          ),
          icon: const Icon(AppIcons.link, size: 14),
          label: Text(l10n.agentBrowserRecoveryTryHttpFetchAction),
          style: OutlinedButton.styleFrom(
            foregroundColor: context.chroma.accent,
            side: BorderSide(
              color: context.chroma.accent.withValues(alpha: 0.45),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            minimumSize: const Size(0, 44),
            visualDensity: VisualDensity.standard,
          ),
        ),
      ),
    };
  }

  Future<void> _showAndSubmitInput(
    BuildContext context,
    WidgetRef ref, {
    required String title,
    required String hint,
    required String prefix,
  }) async {
    final response = await _showBrowserRecoveryInputDialog(
      context,
      title: title,
      hint: hint,
      explanation: [
        _browserRecoveryReasonLabel(
          AppLocalizations.of(context)!,
          recovery.reason,
        ),
        _browserRecoveryDescription(AppLocalizations.of(context)!, recovery),
        if (recovery.host case final host?)
          AppLocalizations.of(context)!.agentBrowserRecoveryHostLabel(host),
        if (recovery.path case final path?)
          AppLocalizations.of(context)!.agentBrowserRecoveryPathLabel(path),
      ].join('\n\n'),
    );
    if (!context.mounted) return;
    final trimmed = response?.trim();
    if (trimmed == null || trimmed.isEmpty) return;
    await _submitBrowserRecovery(context, ref, '$prefix: $trimmed');
  }

  Future<void> _submitBrowserRecovery(
    BuildContext context,
    WidgetRef ref,
    String feedback,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    bool submitted;
    try {
      submitted = await ref
          .read(agentRunLifecycleActionsProvider)
          .submitFeedback(runSyncId, feedback);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRunFeedbackSubmissionDegraded,
        fields: {'run': LogValue.ref(LogRef.agentRun(runSyncId))},
        error: error,
        localErrorDetail: true,
      );
      submitted = false;
    }
    if (submitted || !context.mounted) return;
    AppFeedback.error(context, l10n.agentBrowserRecoverySubmitUnavailable);
  }
}

/// "Connect Google" shortcut shown when a connector capability failed for a
/// missing account or scope class. Unlike [AgentBrowserRecoveryCard] there is
/// no pause/resume: the CTA only deep-links to connector settings, and the
/// card hides itself once the relevant account satisfies the missing family
/// and scope class.
class AgentConnectorAuthRecoveryCard extends ConsumerWidget {
  const AgentConnectorAuthRecoveryCard({super.key, required this.recovery});

  final AgentConnectorAuthRecovery recovery;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final snapshot = ref
        .watch(googleConnectorSettingsSnapshotProvider)
        .asData
        ?.value;
    if (snapshot != null && _accessSatisfied(snapshot)) {
      return const SizedBox.shrink();
    }
    final product = _connectorProductForFamily(recovery.family);
    final productLabel = googleConnectorProductLabel(l10n, product);
    final title = l10n.agentConnectorAuthRecoveryTitle;
    // Settings offers Reconnect, not Connect, while the failing account still
    // has a row; a disconnected row counts as no row.
    final account = snapshot == null ? null : _matchingAccount(snapshot);
    final needsReconnect =
        recovery.reason == AgentConnectorAuthBlockedReason.notConnected &&
        account != null &&
        account.disconnectedAt == null;
    final cta = needsReconnect
        ? l10n.agentConnectorAuthRecoveryReconnectCta
        : l10n.agentConnectorAuthRecoveryConnectCta;
    final body = switch ((recovery.reason, recovery.scopeClass)) {
      (AgentConnectorAuthBlockedReason.notConnected, _) =>
        needsReconnect
            ? l10n.agentConnectorAuthRecoveryReconnectBody(productLabel)
            : l10n.agentConnectorAuthRecoveryNotConnectedBody(productLabel),
      (
        AgentConnectorAuthBlockedReason.scopeMissing,
        AgentConnectorScopeClass.write,
      ) =>
        l10n.agentConnectorAuthRecoveryWriteBody(productLabel),
      (AgentConnectorAuthBlockedReason.scopeMissing, _) =>
        l10n.agentConnectorAuthRecoveryScopeMissingBody(productLabel),
    };
    final keySuffix = recovery.family.jsonName;
    return Semantics(
      key: ValueKey(
        '${ScenarioKeys.agentConnectorAuthRecoveryRowPrefix}.$keySuffix',
      ),
      container: true,
      label: title,
      child: AgentWorkbenchSurface(
        tone: AgentWorkbenchTone.attention,
        margin: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
        padding: const EdgeInsets.all(AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(
                    AppIcons.link,
                    size: 15,
                    color: context.chroma.warning,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Expanded(
                  child: Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        title,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: context.chroma.warning,
                        ),
                      ),
                      _StatusChip(
                        label: productLabel,
                        visual: _StatusVisual(
                          icon: AppIcons.link,
                          color: context.chroma.warning,
                        ),
                        compact: true,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              body,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textSecondary,
                height: 1.35,
              ),
            ),
            const SizedBox(height: AppSpacing.s),
            Semantics(
              button: true,
              label: cta,
              child: FilledButton.icon(
                key: ValueKey(
                  '${ScenarioKeys.agentConnectorAuthRecoveryConnectButtonPrefix}'
                  '.$keySuffix',
                ),
                onPressed: () => _openConnectorSettings(context),
                icon: const Icon(AppIcons.link, size: 15),
                label: Text(cta),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The account row the failure refers to: the recorded account of the
  /// failing product, or the primary account for a record without one.
  ConnectorAccountSummary? _matchingAccount(
    GoogleConnectorSettingsSnapshot snapshot,
  ) {
    if (!recovery.hasAccountRef) return snapshot.primaryAccount;
    final product = _connectorProductForFamily(recovery.family);
    return snapshot.accounts
        .where(
          (account) =>
              account.accountUuid == recovery.accountRef &&
              account.provider.storageValue == product.storageValue,
        )
        .firstOrNull;
  }

  bool _accessSatisfied(GoogleConnectorSettingsSnapshot snapshot) {
    final product = _connectorProductForFamily(recovery.family);
    final account = _matchingAccount(snapshot);
    if (account == null ||
        account.disconnectedAt != null ||
        account.status.storageValue != 'connected') {
      return false;
    }
    final access = googleConnectorProductAccess(
      grantedScopes: account.grantedScopes,
      product: product,
    );
    return switch (recovery.scopeClass) {
      AgentConnectorScopeClass.read => access.readGranted,
      AgentConnectorScopeClass.write => access.writeGranted,
    };
  }

  void _openConnectorSettings(BuildContext context) {
    if (PlatformUI.isDesktop) {
      // Run cards live inside nested navigators (chat shell / run detail);
      // the settings shell must open on the root navigator.
      Navigator.of(context, rootNavigator: true).push(
        platformPageRoute(
          builder: (_) => const DesktopSettingsShell(
            initialCategory: SettingsCategory.connectors,
            initialPaneBuilder: _connectorSettingsPane,
          ),
        ),
      );
      return;
    }
    Navigator.of(context).push(
      platformPageRoute(builder: (_) => const GoogleConnectorSettingsScreen()),
    );
  }
}

Widget _connectorSettingsPane(BuildContext context) =>
    const GoogleConnectorSettingsScreen();

GoogleConnectorProduct _connectorProductForFamily(AgentConnectorFamily family) {
  return switch (family) {
    AgentConnectorFamily.drive => GoogleConnectorProduct.drive,
    AgentConnectorFamily.gmail => GoogleConnectorProduct.gmail,
    AgentConnectorFamily.calendar => GoogleConnectorProduct.calendar,
    AgentConnectorFamily.contacts => GoogleConnectorProduct.contacts,
  };
}

/// Decodes percent-encoded non-ASCII text in a URL path, for display only.
///
/// "Pelje%C5%A1ac" reads as "Pelješac", the way the user would type it. An
/// escaped ASCII byte such as `%2F` or `%3F` stays encoded so it can never
/// pose as a path or query delimiter. A broken UTF-8 sequence, or text that
/// would hide or reorder characters, keeps the whole path encoded. Decoding
/// never throws: the approval still binds to the exact encoded address.
String _readableUrlPath(String path) {
  if (!path.contains('%')) return path;
  final out = StringBuffer();
  var index = 0;
  while (index < path.length) {
    final lead = _percentByte(path, index);
    if (lead == null || lead < 0x80) {
      final end = lead == null ? index + 1 : index + 3;
      out.write(path.substring(index, end));
      index = end;
      continue;
    }
    final length = lead >= 0xC2 && lead <= 0xDF
        ? 2
        : lead >= 0xE0 && lead <= 0xEF
        ? 3
        : lead >= 0xF0 && lead <= 0xF4
        ? 4
        : 0;
    if (length == 0) return path;
    final bytes = <int>[];
    for (var offset = 0; offset < length; offset++) {
      final byte = _percentByte(path, index + offset * 3);
      if (byte == null) return path;
      bytes.add(byte);
    }
    final decoded = const Utf8Decoder(allowMalformed: true).convert(bytes);
    if (decoded.runes.length != 1 || _hidesText(decoded.runes.single)) {
      return path;
    }
    out.write(decoded);
    index += length * 3;
  }
  return out.toString();
}

/// The byte encoded by a `%XX` escape at [index], or null if there is none.
int? _percentByte(String text, int index) {
  if (index + 3 > text.length || text.codeUnitAt(index) != 0x25) return null;
  final high = _hexValue(text.codeUnitAt(index + 1));
  final low = _hexValue(text.codeUnitAt(index + 2));
  return high == null || low == null ? null : high * 16 + low;
}

int? _hexValue(int unit) => switch (unit) {
  >= 0x30 && <= 0x39 => unit - 0x30,
  >= 0x41 && <= 0x46 => unit - 0x37,
  >= 0x61 && <= 0x66 => unit - 0x57,
  _ => null,
};

/// Controls, bidi overrides, invisible separators and the replacement
/// character could disguise an address, so they are never decoded.
bool _hidesText(int rune) =>
    rune <= 0x9F ||
    rune == 0xAD ||
    rune == 0x061C ||
    rune == 0x180E ||
    (rune >= 0x200B && rune <= 0x200F) ||
    (rune >= 0x2028 && rune <= 0x202E) ||
    (rune >= 0x2060 && rune <= 0x206F) ||
    rune == 0xFEFF ||
    (rune >= 0xFFF9 && rune <= 0xFFFD) ||
    (rune >= 0xE0000 && rune <= 0xE007F);
