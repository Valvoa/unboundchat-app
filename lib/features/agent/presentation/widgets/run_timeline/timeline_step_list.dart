// SPDX-License-Identifier: MIT
part of '../agent_run_timeline.dart';

String? _delegationChildRunSyncId(AgentRunStep step) {
  if (step.capability != 'delegate_task') return null;
  final output = _AuditStep._decodeStepJson(step.outputJson, stepId: step.id);
  final safeFields = output?['safeResultFields'];
  if (safeFields is! Map) return null;
  final value = safeFields['childRunSyncId']?.toString().trim();
  return value == null || value.isEmpty ? null : value;
}

class _SubagentLane extends StatelessWidget {
  const _SubagentLane({
    required this.childRunSyncId,
    required this.childState,
    required this.childStatus,
    this.onOpenChildRun,
  });

  final String childRunSyncId;
  final AgentRunTimelineState? childState;
  final AgentRunFeatureStatus? childStatus;
  final void Function(String childRunSyncId)? onOpenChildRun;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final run = childState?.run;
    final status = childStatus ?? AgentRunFeatureStatus.queued;
    final title = _safeLine(run?.title, maxChars: 140) ?? l10n.agentRunUntitled;
    final steps = childState?.steps ?? const <AgentRunStep>[];
    final activity = steps.isNotEmpty
        ? _StepDisplay.from(l10n, steps.last).title
        : childState == null
        ? agentRunStatusLabel(l10n, status)
        : _runProgressLabel(l10n, childState!);
    final lane = Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.s),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rM,
        border: Border.all(color: context.chroma.borderStrong),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.agentRunPaneSubtask,
            style: AppTypography.badge.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
          const SizedBox(height: 3),
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _stepTitleStyle(context),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              _StatusChip(
                label: agentRunStatusLabel(l10n, status),
                visual: _StatusVisual.forStatus(context, status),
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 3),
          Row(
            children: [
              Expanded(
                child: Text(
                  activity,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              _PillText(label: l10n.agentRunPaneChildSteps(steps.length)),
            ],
          ),
        ],
      ),
    );
    final callback = onOpenChildRun;
    return Semantics(
      key: ValueKey(ScenarioKeys.agentRunSubagentLane(childRunSyncId)),
      button: callback != null,
      label: '${l10n.agentRunPaneSubtask}. $title. $activity',
      child: callback == null
          ? lane
          : Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: () => callback(childRunSyncId),
                borderRadius: AppRadius.rS,
                child: lane,
              ),
            ),
    );
  }
}

class _StepDisplay {
  const _StepDisplay({
    required this.title,
    this.detail,
    this.recoveryHint,
    this.capabilityLabel,
    this.permissionDecision,
    this.orchestratorAction,
    this.family,
    this.groupKey,
    this.accessLabel,
    this.inputKeys = const <String>[],
  });

  final String title;
  final String? detail;
  final String? recoveryHint;
  final String? capabilityLabel;
  final AgentPermissionDecision? permissionDecision;
  final String? orchestratorAction;

  /// Friendly activity family of the capability, when it has one.
  final AgentActivityFamily? family;

  /// Consecutive steps sharing a non-null key collapse into one group row.
  final String? groupKey;

  /// Permission category the capability ran under (already audited).
  final String? accessLabel;

  /// Sanitized argument names from the input audit (names only, no values).
  final List<String> inputKeys;

  /// Extra lines revealed when the row expands. Only values already present
  /// in the step's sanitized audit metadata are listed.
  List<_StepDetailLine> expandedLines(AppLocalizations l10n) {
    return [
      if (capabilityLabel != null && capabilityLabel != title)
        _StepDetailLine(
          icon: AppIcons.buildOutlined,
          text: l10n.agentRunStepToolLabel(capabilityLabel!),
        ),
      if (accessLabel != null)
        _StepDetailLine(
          icon: AppIcons.shieldOutlined,
          text: l10n.agentRunStepAccessLabel(accessLabel!),
        ),
      if (inputKeys.isNotEmpty)
        _StepDetailLine(
          icon: AppIcons.dataObject,
          text: l10n.agentRunStepInputsLabel(inputKeys.join(', ')),
        ),
    ];
  }

  static _StepDisplay from(AppLocalizations l10n, AgentRunStep step) {
    final audit = _AuditStep.from(step);
    final orchestrator = _OrchestratorStep.from(step);
    if (audit != null) {
      final category = _categoryLabel(l10n, audit.category);
      final capability = audit.capabilityName ?? step.capability;
      final family = agentActivityFamilyByCapability[capability];
      final isPermissionStep =
          audit.permissionDecision ==
              AgentPermissionDecision.needsConfirmation ||
          audit.permissionDecision == AgentPermissionDecision.deny;
      final groupKey = isPermissionStep || family == null
          ? null
          : 'family:${family.name}';
      final fileOperation = audit.fileOperation;
      if (fileOperation != null) {
        return _StepDisplay(
          title:
              _capabilityLabel(l10n, audit.capabilityName) ??
              _safeActionLabel(fileOperation.operationKind),
          detail: _fileOperationDetail(l10n, fileOperation) ?? category,
          recoveryHint: _fileOperationRecoveryHint(l10n, fileOperation),
          capabilityLabel: fileOperation.scopeLabel(l10n),
          permissionDecision: audit.permissionDecision,
          family: family,
          groupKey: groupKey,
          accessLabel: category,
          inputKeys: audit.inputKeys,
        );
      }
      return _StepDisplay(
        title: _auditTitle(
          l10n,
          audit,
          step.status,
          capability: capability,
          family: family,
        ),
        detail:
            _stepErrorDetail(l10n, step) ??
            _browserWebStepDetail(l10n, audit) ??
            _auditOutcomeDetail(l10n, audit) ??
            (isPermissionStep ? category : null),
        recoveryHint: step.status == AgentRunStepStatus.failed
            ? agentFailureRecoveryHint(l10n, audit.failureCategory)
            : null,
        capabilityLabel: _capabilityLabel(l10n, capability),
        permissionDecision: audit.permissionDecision,
        family: family,
        groupKey: groupKey,
        accessLabel: isPermissionStep ? null : category,
        inputKeys: audit.inputKeys,
      );
    }
    if (orchestrator != null) {
      return _StepDisplay(
        title:
            _orchestratorActionLabel(l10n, orchestrator.action) ??
            _safeActionLabel(orchestrator.action),
        detail:
            _stepErrorDetail(l10n, step) ??
            _orchestratorDetail(l10n, orchestrator) ??
            _safeLine(step.detail),
        capabilityLabel: _capabilityLabel(l10n, orchestrator.capabilityName),
        orchestratorAction: orchestrator.action,
        groupKey: 'orchestrator:${orchestrator.action}',
      );
    }
    final research = _DeepResearchStep.from(step);
    if (research != null) {
      return _StepDisplay(
        title:
            _deepResearchTitle(l10n, research.kind) ??
            _safeActionLabel(research.kind),
        detail:
            _stepErrorDetail(l10n, step) ??
            _deepResearchDetail(l10n, research) ??
            _safeLine(step.detail),
        capabilityLabel: _capabilityLabel(l10n, step.capability),
      );
    }
    final family = agentActivityFamilyByCapability[step.capability];
    final rawTitle = _safeLine(step.title, maxChars: 140);
    final genericTitle =
        rawTitle == null ||
        rawTitle == 'Agent capability' ||
        RegExp(r'^[a-z0-9_]+$').hasMatch(rawTitle);
    return _StepDisplay(
      title:
          (genericTitle
              ? _orchestratorActionLabel(l10n, rawTitle) ??
                    _friendlyActivityTitle(
                      l10n,
                      step.status,
                      capability: step.capability,
                      family: family,
                    )
              : null) ??
          rawTitle ??
          _stepStatusLabel(l10n, step.status),
      detail: _stepErrorDetail(l10n, step) ?? _safeLine(step.detail),
      capabilityLabel: _capabilityLabel(l10n, step.capability),
      family: family,
      groupKey: genericTitle && family != null ? 'family:${family.name}' : null,
    );
  }

  /// Capability steps are titled by what the agent did, not by the audit's
  /// permission outcome. Permission wording is reserved for steps that are
  /// actually a permission wait or denial.
  static String _auditTitle(
    AppLocalizations l10n,
    _AuditStep audit,
    AgentRunStepStatus status, {
    required String? capability,
    required AgentActivityFamily? family,
  }) {
    if (audit.permissionDecision == AgentPermissionDecision.needsConfirmation) {
      return l10n.agentPermissionWaitingForConfirmation;
    }
    if (audit.permissionDecision == AgentPermissionDecision.deny) {
      return l10n.agentPermissionDeniedStatus;
    }
    final host = family == AgentActivityFamily.browsingWeb
        ? _safeHostLabel(audit.stringField('host'))
        : null;
    return _friendlyActivityTitle(
          l10n,
          status,
          capability: capability,
          family: family,
          host: host,
        ) ??
        _capabilityLabel(l10n, capability) ??
        _categoryLabel(l10n, audit.category);
  }

  static String? _friendlyActivityTitle(
    AppLocalizations l10n,
    AgentRunStepStatus status, {
    required String? capability,
    required AgentActivityFamily? family,
    String? host,
  }) {
    if (family == null) return null;
    if (status == AgentRunStepStatus.completed) {
      return agentActivityDoneLabel(l10n, capability: capability, target: host);
    }
    return agentActivityLabel(
      l10n,
      action: '',
      capability: capability,
      target: host,
    );
  }
}

String? _safeHostLabel(String? raw) {
  final host = raw?.trim().toLowerCase();
  if (host == null || host.isEmpty || host.length > 80) return null;
  if (!RegExp(r'^[a-z0-9.-]+$').hasMatch(host)) return null;
  return host;
}

/// One-line outcome from sanitized result counts, when the audit has one.
String? _auditOutcomeDetail(AppLocalizations l10n, _AuditStep audit) {
  final sources =
      audit.intField('persisted_source_count') ??
      audit.intField('source_count');
  if (sources != null && sources > 0) {
    return l10n.agentRunSourcesCount(sources);
  }
  final links = audit.intField('link_count');
  if (links != null && links >= 0) {
    return '$links ${l10n.links.toLowerCase()}';
  }
  for (final key in const [
    'returned_count',
    'returned_record_count',
    'message_count',
    'event_count',
    'contact_count',
    'matched_row_count',
    'candidate_count',
  ]) {
    final count = audit.intField(key);
    if (count != null && count >= 0) {
      return l10n.agentRunCountDetail(count.toString());
    }
  }
  return null;
}

class _FinalResultSection extends StatelessWidget {
  const _FinalResultSection({
    required this.state,
    required this.liveTrace,
    required this.compact,
    required this.postMortem,
    this.onRetryRequested,
    this.onContinueMoreSteps,
  });

  final AgentRunTimelineState state;
  final AgentRunLiveTraceSnapshot liveTrace;
  final bool compact;
  final AgentRunPostMortem? postMortem;
  final VoidCallback? onRetryRequested;
  final VoidCallback? onContinueMoreSteps;

  @override
  Widget build(BuildContext context) {
    final run = state.run;
    if (run == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final markdown = run.resultMarkdown?.trim();
    final hasResult = markdown != null && markdown.isNotEmpty;
    final streamingMarkdown = state.canCancel
        ? liveTrace.modelTextForLatestTurn(
            AgentModelStreamDeltaKind.finalAnswerDelta,
          )
        : '';
    final hasStreamingResult = streamingMarkdown.trim().isNotEmpty;
    final safeError = _safeLine(
      state.safeMessage ?? run.errorMessage,
      maxChars: 240,
    );
    final shouldShowError =
        !hasResult &&
        (state.status == AgentRunFeatureStatus.failed ||
            state.status == AgentRunFeatureStatus.cancelled ||
            state.status == AgentRunFeatureStatus.interruptedRecoverable);
    if (!hasResult && !hasStreamingResult && !shouldShowError) {
      return const SizedBox.shrink();
    }
    if (!hasResult && postMortem != null) {
      return Padding(
        padding: EdgeInsets.fromLTRB(12, compact ? 6 : 10, 12, compact ? 4 : 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (hasStreamingResult) ...[
              Semantics(
                key: const ValueKey(ScenarioKeys.agentStreamingAnswer),
                liveRegion: true,
                child: LightweightMarkdown(
                  content: Utf16Sanitizer.prepareForTextLayout(
                    streamingMarkdown,
                  ),
                  style: AppTypography.controlValue.copyWith(
                    color: context.chroma.textSecondary,
                    height: 1.45,
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.s),
            ],
            AgentRunPostMortemCard(
              postMortem: postMortem!,
              details: safeError,
              compact: compact,
              onRetryRequested: onRetryRequested,
              onContinueMoreSteps: onContinueMoreSteps,
            ),
          ],
        ),
      );
    }
    if (hasResult) {
      // Same renderer as a finished assistant message, selectable, on a
      // neutral surface: success is carried by the status, not a green slab.
      return Padding(
        padding: EdgeInsets.fromLTRB(12, compact ? 6 : 10, 12, compact ? 4 : 8),
        child: AgentWorkbenchSurface(
          key: const ValueKey('agent-run-final-result'),
          padding: EdgeInsets.all(compact ? AppSpacing.s : AppSpacing.m),
          borderRadius: AppRadius.rM,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _InlineStatusNote(
                icon: AppIcons.checkCircleOutline,
                color: context.chroma.success,
                text: l10n.agentRunFinalResult,
              ),
              const SizedBox(height: AppSpacing.s),
              TextBubble.content(content: markdown, isUser: false),
            ],
          ),
        ),
      );
    }
    final body = hasStreamingResult
        ? streamingMarkdown
        : safeError ??
              (state.status == AgentRunFeatureStatus.cancelled
                  ? l10n.agentProgressCancelled
                  : l10n.agentRunSafeErrorFallback);
    return Padding(
      padding: EdgeInsets.fromLTRB(12, compact ? 6 : 10, 12, compact ? 4 : 8),
      child: AgentWorkbenchSurface(
        tone: hasStreamingResult
            ? AgentWorkbenchTone.live
            : AgentWorkbenchTone.danger,
        padding: EdgeInsets.all(compact ? AppSpacing.s : AppSpacing.m),
        borderRadius: AppRadius.rM,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!hasStreamingResult) ...[
              _InlineStatusNote(
                icon: AppIcons.errorOutline,
                color: context.chroma.danger,
                text: l10n.agentRunError,
              ),
              const SizedBox(height: 6),
            ],
            if (hasStreamingResult)
              Semantics(
                key: const ValueKey(ScenarioKeys.agentStreamingAnswer),
                liveRegion: true,
                child: LightweightMarkdown(
                  content: Utf16Sanitizer.prepareForTextLayout(body),
                  style: AppTypography.controlValue.copyWith(
                    color: context.chroma.textSecondary,
                    height: 1.45,
                  ),
                ),
              )
            else
              SelectableText(
                body,
                style: AppTypography.supporting.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _EmptyStepsRow extends StatelessWidget {
  const _EmptyStepsRow({required this.compact});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return _InlineStatusNote(
      icon: AppIcons.infoOutline,
      color: context.chroma.textDisabled,
      text: l10n.agentRunNoSteps,
    );
  }
}

class _TimelineMessage extends StatelessWidget {
  const _TimelineMessage({
    required this.icon,
    required this.message,
    required this.compact,
  });

  final IconData icon;
  final String message;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.all(compact ? AppSpacing.s : AppSpacing.m),
      child: _InlineStatusNote(
        icon: icon,
        color: context.chroma.textTertiary,
        text: message,
      ),
    );
  }
}

class _InlineStatusNote extends StatelessWidget {
  const _InlineStatusNote({
    required this.icon,
    required this.color,
    required this.text,
  });

  final IconData icon;
  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Text(
            text,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
        ),
      ],
    );
  }
}

class _MetaChip extends StatelessWidget {
  const _MetaChip({required this.icon, required this.label, this.keyValue});

  final IconData icon;
  final String label;
  final String? keyValue;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: keyValue == null ? null : ValueKey(keyValue),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rPill,
        border: Border.all(color: context.chroma.borderStrong),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: context.chroma.textDisabled),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.compactLabel.copyWith(
                color: context.chroma.textTertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PillText extends StatelessWidget {
  const _PillText({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rPill,
        border: Border.all(color: context.chroma.borderStrong),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: AppTypography.compactLabel.copyWith(
          color: context.chroma.textTertiary,
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    super.key,
    required this.label,
    required this.visual,
    this.compact = false,
  });

  final String label;
  final _StatusVisual visual;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6 : 8,
        vertical: compact ? 2 : 3,
      ),
      decoration: BoxDecoration(
        color: visual.color.withValues(alpha: 0.12),
        borderRadius: AppRadius.rPill,
        border: Border.all(color: visual.color.withValues(alpha: 0.45)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: AppTypography.compactLabel.copyWith(
          fontWeight: FontWeight.w600,
          color: visual.color,
        ),
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.visual, this.small = false});

  final _StatusVisual visual;
  final bool small;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: small ? 18 : 24,
      child: Center(
        child: AgentTimelineNode(color: visual.color, running: visual.running),
      ),
    );
  }
}

class _StatusVisual {
  const _StatusVisual({
    required this.icon,
    required this.color,
    this.running = false,
  });

  final IconData icon;
  final Color color;
  final bool running;

  static _StatusVisual forStatus(
    BuildContext context,
    AgentRunFeatureStatus status,
  ) {
    return _StatusVisual(
      icon: agentRunStatusIcon(status),
      color: agentRunStatusColor(context, status),
    );
  }

  static _StatusVisual forStep(
    BuildContext context,
    AgentRunStepStatus status,
    _StepDisplay display,
  ) {
    if (display.permissionDecision == AgentPermissionDecision.deny) {
      return _StatusVisual(
        icon: AppIcons.doNotDisturbOutlined,
        color: context.chroma.danger,
      );
    }
    if (display.permissionDecision ==
        AgentPermissionDecision.needsConfirmation) {
      return _StatusVisual(
        icon: AppIcons.hourglass,
        color: context.chroma.warning,
      );
    }
    if (display.orchestratorAction == AgentOrchestratorProgress.retrying) {
      return _StatusVisual(
        icon: AppIcons.refresh,
        color: context.chroma.warning,
      );
    }
    return switch (status) {
      AgentRunStepStatus.completed => _StatusVisual(
        icon: AppIcons.check,
        color: context.chroma.success,
      ),
      AgentRunStepStatus.failed => _StatusVisual(
        icon: AppIcons.errorOutline,
        color: context.chroma.danger,
      ),
      AgentRunStepStatus.skipped => _StatusVisual(
        icon: AppIcons.doNotDisturbOutlined,
        color: context.chroma.textDisabled,
      ),
      AgentRunStepStatus.running => _StatusVisual(
        icon: AppIcons.sync,
        color: context.chroma.accent,
        running: true,
      ),
      AgentRunStepStatus.queued => _StatusVisual(
        icon: AppIcons.schedule,
        color: context.chroma.warning,
      ),
    };
  }
}

class _OrchestratorStep {
  const _OrchestratorStep({
    required this.action,
    required this.safeFields,
    this.capabilityName,
  });

  final String action;
  final String? capabilityName;
  final Map<String, Object?> safeFields;

  static _OrchestratorStep? from(AgentRunStep step) {
    final raw = step.outputJson ?? step.inputJson;
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected orchestrator step object');
      }
      if (decoded['source'] != 'agent_orchestrator') return null;
      final action = decoded['action']?.toString();
      if (action == null || action.isEmpty) return null;
      final rawSafeFields = decoded['safeFields'];
      final safeFields = <String, Object?>{};
      if (rawSafeFields is Map) {
        for (final entry in rawSafeFields.entries) {
          final value = entry.value;
          if (value == null ||
              value is num ||
              value is bool ||
              value is String) {
            safeFields[entry.key.toString()] = value;
          }
        }
      }
      return _OrchestratorStep(
        action: action,
        capabilityName: decoded['capability']?.toString(),
        safeFields: safeFields,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentTimelineOrchestratorStepTrace,
        fields: {'step': LogValue.ref(LogRef.rowId(step.id))},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }
}

class _DeepResearchStep {
  const _DeepResearchStep({required this.kind, required this.fields});

  final String kind;
  final Map<String, Object?> fields;

  int? intField(String key) {
    final value = fields[key];
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static _DeepResearchStep? from(AgentRunStep step) {
    final raw = step.outputJson ?? step.inputJson;
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected research step object');
      }
      if (decoded['source'] != 'deep_research') return null;
      final kind = decoded['kind']?.toString();
      if (kind == null || kind.isEmpty) return null;
      final fields = <String, Object?>{};
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (value == null || value is num || value is bool || value is String) {
          fields[entry.key] = value;
        }
      }
      return _DeepResearchStep(kind: kind, fields: fields);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentTimelineResearchStepTrace,
        fields: {'step': LogValue.ref(LogRef.rowId(step.id))},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }
}

class _AuditStep {
  const _AuditStep({
    required this.category,
    required this.permissionDecision,
    required this.capabilityName,
    required this.safeFields,
    this.fileOperation,
    this.failureCategory,
    this.inputKeys = const <String>[],
  });

  final AgentPermissionCategory category;
  final AgentPermissionDecision permissionDecision;
  final String? capabilityName;
  final Map<String, Object?> safeFields;
  final _FileOperationAudit? fileOperation;
  final AgentFailureCategory? failureCategory;

  /// Argument names recorded by the input audit. Values are never stored
  /// there; names are schema tokens and are filtered to a safe shape.
  final List<String> inputKeys;

  static _AuditStep? from(AgentRunStep step) {
    final input = _decodeStepJson(step.inputJson, stepId: step.id);
    final output = _decodeStepJson(step.outputJson, stepId: step.id);
    final decoded = output ?? input;
    if (decoded == null) return null;
    final category = agentPermissionCategoryFromJson(
      decoded['category']?.toString(),
    );
    final decision = _decisionFromJson(
      decoded['permissionDecision']?.toString(),
    );
    if (category == null || decision == null) return null;
    final inputOperation = _FileOperationAudit.from(input?['fileOperation']);
    final outputOperation = _FileOperationAudit.from(output?['fileOperation']);
    final safeResultFields = output?['safeResultFields'];
    final safeFields = <String, Object?>{};
    for (final rawFields in [input?['safeInputFields'], safeResultFields]) {
      if (rawFields is! Map) continue;
      for (final entry in rawFields.entries) {
        final value = entry.value;
        if (value == null || value is num || value is bool || value is String) {
          safeFields[entry.key.toString()] = value;
        }
      }
    }
    return _AuditStep(
      category: category,
      permissionDecision: decision,
      capabilityName: decoded['capability']?.toString(),
      safeFields: safeFields,
      fileOperation: inputOperation?.merge(outputOperation) ?? outputOperation,
      inputKeys: _safeInputKeys(input?['argumentKeys']),
      failureCategory: safeResultFields is Map
          ? AgentFailureCategory.fromJson(
              safeResultFields[agentFailureCategoryResultKey],
            )
          : null,
    );
  }

  static List<String> _safeInputKeys(Object? raw) {
    if (raw is! List) return const <String>[];
    return raw
        .map((value) => value?.toString().trim() ?? '')
        .where((key) => RegExp(r'^[A-Za-z][A-Za-z0-9_]{0,39}$').hasMatch(key))
        .take(8)
        .toList(growable: false);
  }

  String? stringField(String key) {
    final value = safeFields[key];
    return value is String ? value : null;
  }

  int? intField(String key) {
    final value = safeFields[key];
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  static Map<String, dynamic>? _decodeStepJson(
    String? raw, {
    required int stepId,
  }) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected timeline step object');
      }
      return decoded;
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentTimelineStepMetadataTrace,
        fields: {'step': LogValue.ref(LogRef.rowId(stepId))},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  static AgentPermissionDecision? _decisionFromJson(String? value) {
    for (final decision in AgentPermissionDecision.values) {
      if (decision.name == value) return decision;
    }
    return null;
  }
}
