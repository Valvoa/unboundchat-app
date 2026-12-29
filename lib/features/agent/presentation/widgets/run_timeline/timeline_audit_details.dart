// SPDX-License-Identifier: MIT
part of '../agent_run_timeline.dart';

class _FileOperationAudit {
  const _FileOperationAudit({
    required this.operationKind,
    required this.scope,
    required this.fields,
  });

  final String operationKind;
  final String scope;
  final Map<String, Object?> fields;

  static _FileOperationAudit? from(Object? raw) {
    if (raw is! Map) return null;
    final operationKind = _safeAuditToken(raw['operation_kind']);
    final scope = _safeAuditToken(raw['scope']);
    if (operationKind == null || scope == null) return null;
    final fields = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key?.toString();
      if (key == null || !_isSafeAuditFieldKey(key)) continue;
      final value = entry.value;
      if (value == null || value is num || value is bool) {
        fields[key] = value;
      } else if (value is String) {
        final safe = _safeLine(value, maxChars: 160);
        if (safe != null) fields[key] = safe;
      }
    }
    return _FileOperationAudit(
      operationKind: operationKind,
      scope: scope,
      fields: fields,
    );
  }

  _FileOperationAudit merge(_FileOperationAudit? next) {
    if (next == null) return this;
    return _FileOperationAudit(
      operationKind: next.operationKind,
      scope: next.scope,
      fields: {...fields, ...next.fields},
    );
  }

  String? stringField(String key) {
    final value = fields[key];
    return value is String ? value : null;
  }

  int? intField(String key) {
    final value = fields[key];
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value);
    return null;
  }

  String? scopeLabel(AppLocalizations l10n) {
    return switch (scope) {
      'workspace' => l10n.agentRunSourceKindWorkspaceFile,
      'project' => l10n.projectVault,
      _ => null,
    };
  }
}

bool _isSafeAuditFieldKey(String key) {
  return RegExp(r'^[A-Za-z0-9_.$-]{1,80}$').hasMatch(key);
}

String? _safeAuditToken(Object? raw) {
  final value = raw?.toString().trim();
  if (value == null || value.isEmpty || value.length > 80) return null;
  if (!RegExp(r'^[a-z0-9_.:-]+$').hasMatch(value)) return null;
  return value;
}

Future<void> _promptForNewRun({
  required BuildContext context,
  required WidgetRef ref,
  required AgentRun parentRun,
  required String title,
  required String description,
  required String hint,
  required String startedMessage,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final query = await showDialog<String>(
    context: context,
    builder: (_) => _NewRunRequestDialog(
      title: title,
      description: description,
      hint: hint,
    ),
  );
  if (query == null || query.isEmpty || !context.mounted) return;

  final result = await ref
      .read(agentRunLifecycleActionsProvider)
      .continueAsNewRun(parentRun: parentRun, userQuery: query);
  if (!context.mounted) return;
  final message = result.started
      ? startedMessage
      : _unsupportedMessage(l10n, result.unsupportedReason);
  AppFeedback.show(
    context,
    message: message,
    level: result.started ? FeedbackLevel.success : FeedbackLevel.error,
  );
}

class _NewRunRequestDialog extends StatefulWidget {
  const _NewRunRequestDialog({
    required this.title,
    required this.description,
    required this.hint,
  });

  final String title;
  final String description;
  final String hint;

  @override
  State<_NewRunRequestDialog> createState() => _NewRunRequestDialogState();
}

class _NewRunRequestDialogState extends State<_NewRunRequestDialog> {
  final controller = TextEditingController();

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      scrollable: true,
      backgroundColor: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      title: Text(
        widget.title,
        style: TextStyle(color: context.chroma.textPrimary),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.description,
            style: TextStyle(color: context.chroma.textSecondary, height: 1.35),
          ),
          const SizedBox(height: AppSpacing.m),
          TextField(
            controller: controller,
            autofocus: true,
            cursorColor: context.chroma.accent,
            style: TextStyle(color: context.chroma.textPrimary),
            decoration: InputDecoration(
              hintText: widget.hint,
              hintStyle: TextStyle(color: context.chroma.textDisabled),
              border: OutlineInputBorder(
                borderSide: BorderSide(color: context.chroma.borderSubtle),
                borderRadius: BorderRadius.circular(AppRadius.s),
              ),
              enabledBorder: OutlineInputBorder(
                borderSide: BorderSide(color: context.chroma.borderSubtle),
                borderRadius: BorderRadius.circular(AppRadius.s),
              ),
              focusedBorder: OutlineInputBorder(
                borderSide: BorderSide(color: context.chroma.accent),
                borderRadius: BorderRadius.circular(AppRadius.s),
              ),
            ),
            maxLines: 3,
            minLines: 1,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            l10n.cancel,
            style: TextStyle(color: context.chroma.textSecondary),
          ),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: context.chroma.accent),
          onPressed: () {
            final text = controller.text.trim();
            if (text.isEmpty) return;
            Navigator.pop(context, text);
          },
          child: Text(l10n.continueButton),
        ),
      ],
    );
  }
}

String _unsupportedMessage(
  AppLocalizations l10n,
  AgentRunContinuationUnsupportedReason? reason,
) {
  return switch (reason) {
    AgentRunContinuationUnsupportedReason.missingModel =>
      l10n.agentUnsupportedModelMissing,
    AgentRunContinuationUnsupportedReason.unsupportedProvider =>
      l10n.agentUnsupportedModelProvider,
    AgentRunContinuationUnsupportedReason.serviceUnavailable =>
      l10n.agentUnsupportedModelServiceUnavailable,
    AgentRunContinuationUnsupportedReason.toolsUnavailable ||
    null => l10n.agentUnsupportedModelTools,
  };
}

_StatusVisual _externalActionVisual(
  BuildContext context,
  AgentExternalActionDraftStatus status,
) {
  return switch (status) {
    AgentExternalActionDraftStatus.pending => _StatusVisual(
      icon: AppIcons.hourglass,
      color: context.chroma.warning,
    ),
    AgentExternalActionDraftStatus.executing ||
    AgentExternalActionDraftStatus.outcomeUnknown => _StatusVisual(
      icon: AppIcons.hourglass,
      color: context.chroma.warning,
    ),
    AgentExternalActionDraftStatus.confirmed => _StatusVisual(
      icon: AppIcons.checkCircleOutline,
      color: context.chroma.success,
    ),
    AgentExternalActionDraftStatus.rejected => _StatusVisual(
      icon: AppIcons.doNotDisturbOutlined,
      color: context.chroma.danger,
    ),
    AgentExternalActionDraftStatus.expired => _StatusVisual(
      icon: AppIcons.autoDeleteOutlined,
      color: context.chroma.textDisabled,
    ),
    AgentExternalActionDraftStatus.executed => _StatusVisual(
      icon: AppIcons.checkCircleOutline,
      color: context.chroma.success,
    ),
  };
}

IconData _externalActionIcon(AgentExternalActionType type) {
  return switch (type) {
    AgentExternalActionType.emailSend ||
    AgentExternalActionType.emailProviderDraftCreate => AppIcons.emailOutlined,
    AgentExternalActionType.calendarCreate ||
    AgentExternalActionType.calendarUpdate ||
    AgentExternalActionType.calendarDelete => AppIcons.calendarToday,
    AgentExternalActionType.driveUpload ||
    AgentExternalActionType.driveShare ||
    AgentExternalActionType.driveDelete ||
    AgentExternalActionType.driveMove => AppIcons.cloud,
    AgentExternalActionType.projectFileTombstone => AppIcons.deleteOutline,
    AgentExternalActionType.instructionFileWrite => AppIcons.editOutlined,
    AgentExternalActionType.browserFormFill ||
    AgentExternalActionType.browserSubmit => AppIcons.travelExplore,
    AgentExternalActionType.paymentSubmit ||
    AgentExternalActionType.bookingSubmit => AppIcons.walletOutlined,
    AgentExternalActionType.publishShare => AppIcons.shareOutlined,
  };
}

bool _isDriveExternalAction(AgentExternalActionType type) {
  return type == AgentExternalActionType.driveUpload ||
      type == AgentExternalActionType.driveShare ||
      type == AgentExternalActionType.driveDelete ||
      type == AgentExternalActionType.driveMove;
}

bool _isBrowserSubmitExternalAction(AgentExternalActionType type) {
  return type == AgentExternalActionType.browserSubmit ||
      type == AgentExternalActionType.paymentSubmit ||
      type == AgentExternalActionType.bookingSubmit ||
      type == AgentExternalActionType.publishShare;
}

bool _hasBrowserSubmitContext(AgentExternalActionDraft draft) {
  if (!_isBrowserSubmitExternalAction(draft.actionType)) return false;
  return draft.context.containsKey('host') ||
      draft.context.containsKey('form_field_count') ||
      draft.context.containsKey('consequence');
}

bool _isGmailEmailAction(AgentExternalActionType type) {
  return type == AgentExternalActionType.emailProviderDraftCreate ||
      type == AgentExternalActionType.emailSend;
}

bool _isCalendarExternalAction(AgentExternalActionType type) {
  return type == AgentExternalActionType.calendarCreate ||
      type == AgentExternalActionType.calendarUpdate ||
      type == AgentExternalActionType.calendarDelete;
}

String _calendarActionConsequence(
  AppLocalizations l10n,
  AgentExternalActionType type,
) {
  return switch (type) {
    AgentExternalActionType.calendarCreate =>
      l10n.agentCalendarActionCreateConsequence,
    AgentExternalActionType.calendarUpdate =>
      l10n.agentCalendarActionUpdateConsequence,
    AgentExternalActionType.calendarDelete =>
      l10n.agentCalendarActionDeleteConsequence,
    _ => l10n.agentCalendarActionUpdateConsequence,
  };
}

String _browserSubmitConsequenceLabel(
  AppLocalizations l10n,
  AgentExternalActionDraft draft,
) {
  final token = _externalActionContextString(draft.context, 'consequence');
  return switch (token) {
    'payment' => l10n.agentBrowserSubmitConsequencePayment,
    'booking' => l10n.agentBrowserSubmitConsequenceBooking,
    'publish' => l10n.agentBrowserSubmitConsequencePublish,
    'destructive' => l10n.agentBrowserSubmitConsequenceDestructive,
    'send' => l10n.agentBrowserSubmitConsequenceSend,
    'submit' => l10n.agentBrowserSubmitConsequenceGeneral,
    _ => switch (draft.actionType) {
      AgentExternalActionType.paymentSubmit =>
        l10n.agentBrowserSubmitConsequencePayment,
      AgentExternalActionType.bookingSubmit =>
        l10n.agentBrowserSubmitConsequenceBooking,
      AgentExternalActionType.publishShare =>
        l10n.agentBrowserSubmitConsequencePublish,
      _ => l10n.agentBrowserSubmitConsequenceGeneral,
    },
  };
}

String? _externalActionContextString(Map<String, dynamic> context, String key) {
  final value = context[key];
  return value is String && value.trim().isNotEmpty ? value : null;
}

int? _externalActionContextInt(Map<String, dynamic> context, String key) {
  final value = context[key];
  return value is int && value >= 0 ? value : null;
}

ButtonStyle _filledRecoveryButtonStyle(BuildContext context) {
  return FilledButton.styleFrom(
    backgroundColor: context.chroma.accent,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    minimumSize: const Size(0, 44),
    visualDensity: VisualDensity.standard,
  );
}

Future<String?> _showBrowserRecoveryInputDialog(
  BuildContext context, {
  required String title,
  required String hint,
  required String explanation,
}) async {
  return showDialog<String>(
    context: context,
    builder: (_) => _BrowserRecoveryInputDialog(
      title: title,
      hint: hint,
      explanation: explanation,
    ),
  );
}

class _BrowserRecoveryInputDialog extends StatefulWidget {
  const _BrowserRecoveryInputDialog({
    required this.title,
    required this.hint,
    required this.explanation,
  });

  final String explanation;

  final String title;
  final String hint;

  @override
  State<_BrowserRecoveryInputDialog> createState() =>
      _BrowserRecoveryInputDialogState();
}

class _BrowserRecoveryInputDialogState
    extends State<_BrowserRecoveryInputDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      backgroundColor: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      title: Text(
        widget.title,
        style: TextStyle(color: context.chroma.textPrimary),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.explanation,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            Semantics(
              textField: true,
              label: l10n.agentBrowserRecoveryInputLabel,
              hint: widget.hint,
              child: TextField(
                controller: _controller,
                autofocus: true,
                cursorColor: context.chroma.accent,
                style: TextStyle(color: context.chroma.textPrimary),
                decoration: InputDecoration(
                  hintText: widget.hint,
                  hintStyle: TextStyle(color: context.chroma.textDisabled),
                  border: OutlineInputBorder(
                    borderSide: BorderSide(color: context.chroma.borderSubtle),
                    borderRadius: BorderRadius.circular(AppRadius.s),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: context.chroma.borderSubtle),
                    borderRadius: BorderRadius.circular(AppRadius.s),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderSide: BorderSide(color: context.chroma.accent),
                    borderRadius: BorderRadius.circular(AppRadius.s),
                  ),
                ),
                maxLines: 4,
                minLines: 2,
                textInputAction: TextInputAction.done,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(backgroundColor: context.chroma.accent),
          onPressed: () {
            final text = _controller.text.trim();
            if (text.isEmpty) return;
            Navigator.pop(context, text);
          },
          child: Text(l10n.agentBrowserRecoverySendInfoAction),
        ),
      ],
    );
  }
}

String _browserRecoveryKeySuffix(AgentBrowserRecovery recovery) {
  return recovery.id ?? recovery.targetId ?? recovery.reason.jsonName;
}

IconData _browserRecoveryIcon(AgentBrowserRecovery recovery) {
  return switch (recovery.reason) {
    AgentBrowserBlockedReason.loginRequired => AppIcons.login,
    AgentBrowserBlockedReason.captchaRequired => AppIcons.shieldOutlined,
    AgentBrowserBlockedReason.unsupportedPage => AppIcons.linkOff,
    AgentBrowserBlockedReason.navigationTimeout => AppIcons.hourglass,
    AgentBrowserBlockedReason.ambiguousTarget => AppIcons.search,
    AgentBrowserBlockedReason.missingUserInput => AppIcons.attachFile,
    AgentBrowserBlockedReason.manualInputRequired => AppIcons.lockOutline,
  };
}

/// The short, localized title of a browser recovery pause.
String agentBrowserRecoveryTitle(
  AppLocalizations l10n,
  AgentBrowserRecovery recovery,
) {
  return switch (recovery.action) {
    AgentBrowserRecoveryAction.openBrowser => switch (recovery.reason) {
      AgentBrowserBlockedReason.loginRequired =>
        l10n.agentBrowserRecoveryLoginTitle,
      AgentBrowserBlockedReason.captchaRequired =>
        l10n.agentBrowserRecoveryCaptchaTitle,
      _ => l10n.agentBrowserRecoveryManualTitle,
    },
    AgentBrowserRecoveryAction.chooseTarget =>
      l10n.agentBrowserRecoveryChooseTargetTitle,
    AgentBrowserRecoveryAction.attachMissingInfo =>
      l10n.agentBrowserRecoveryMissingInfoTitle,
    AgentBrowserRecoveryAction.tryHttpFetchFallback =>
      l10n.agentBrowserRecoveryHttpFallbackTitle,
  };
}

String _browserRecoveryDescription(
  AppLocalizations l10n,
  AgentBrowserRecovery recovery,
) {
  return switch (recovery.action) {
    AgentBrowserRecoveryAction.openBrowser =>
      l10n.agentBrowserRecoveryManualDescription,
    AgentBrowserRecoveryAction.chooseTarget =>
      l10n.agentBrowserRecoveryChooseTargetDescription,
    AgentBrowserRecoveryAction.attachMissingInfo =>
      l10n.agentBrowserRecoveryMissingInfoDescription,
    AgentBrowserRecoveryAction.tryHttpFetchFallback =>
      l10n.agentBrowserRecoveryHttpFallbackDescription,
  };
}

String _browserRecoveryReasonLabel(
  AppLocalizations l10n,
  AgentBrowserBlockedReason reason,
) {
  return switch (reason) {
    AgentBrowserBlockedReason.loginRequired =>
      l10n.agentBrowserRecoveryReasonLogin,
    AgentBrowserBlockedReason.captchaRequired =>
      l10n.agentBrowserRecoveryReasonCaptcha,
    AgentBrowserBlockedReason.unsupportedPage =>
      l10n.agentBrowserRecoveryReasonUnsupported,
    AgentBrowserBlockedReason.navigationTimeout =>
      l10n.agentBrowserRecoveryReasonTimeout,
    AgentBrowserBlockedReason.ambiguousTarget =>
      l10n.agentBrowserRecoveryReasonAmbiguousTarget,
    AgentBrowserBlockedReason.missingUserInput =>
      l10n.agentBrowserRecoveryReasonMissingInfo,
    AgentBrowserBlockedReason.manualInputRequired =>
      l10n.agentBrowserRecoveryReasonManualInput,
  };
}

/// The resume message sent to the agent when the user finishes a manual
/// browser step (sign-in, check, or other page step) themselves.
String agentBrowserRecoveryCompletionFeedback(AgentBrowserRecovery recovery) {
  return switch (recovery.reason) {
    AgentBrowserBlockedReason.loginRequired =>
      'The user completed the required browser login manually. Re-inspect the '
          'current browser session and continue without asking for passwords, '
          'payment data, government IDs, or one-time codes in chat.',
    AgentBrowserBlockedReason.captchaRequired =>
      'The user completed the CAPTCHA or anti-bot step manually in the '
          'browser. Re-inspect the current browser session and continue.',
    _ =>
      'The user completed the required browser step manually. Re-inspect the '
          'current browser session and continue without asking for credentials, '
          'payment data, government IDs, or one-time codes in chat.',
  };
}

String _statusLabel(AppLocalizations l10n, AgentRunFeatureStatus status) {
  return agentRunStatusLabel(l10n, status);
}

String _runProgressLabel(AppLocalizations l10n, AgentRunTimelineState state) {
  final run = state.run;
  if (run == null) return _statusLabel(l10n, state.status);
  final progress = _safeLine(run.progressLabel, maxChars: 140);
  if (progress == null) return _statusLabel(l10n, state.status);
  return _orchestratorActionLabel(l10n, progress) ??
      _deepResearchTitle(l10n, progress) ??
      progress;
}

String _stepStatusLabel(AppLocalizations l10n, AgentRunStepStatus status) {
  return switch (status) {
    AgentRunStepStatus.queued => l10n.agentRunStepStatusQueued,
    AgentRunStepStatus.running => l10n.agentRunStepStatusRunning,
    AgentRunStepStatus.completed => l10n.agentRunStepStatusCompleted,
    AgentRunStepStatus.failed => l10n.agentRunStepStatusFailed,
    AgentRunStepStatus.skipped => l10n.agentRunStepStatusSkipped,
  };
}

String? _stepTimingLabel(AppLocalizations l10n, AgentRunStep step) {
  final started = step.startedAt;
  final completed = step.completedAt;
  if (started != null && completed != null && !completed.isBefore(started)) {
    return l10n.agentRunStepDuration(
      _formatDuration(completed.difference(started)),
    );
  }
  if (started != null && step.status == AgentRunStepStatus.running) {
    return l10n.agentRunStepStarted;
  }
  return null;
}

String? _stepErrorDetail(AppLocalizations l10n, AgentRunStep step) {
  if (step.status != AgentRunStepStatus.failed) return null;
  return _safeLine(step.errorMessage, maxChars: 180) ??
      l10n.agentRunSafeErrorFallback;
}

String? _orchestratorDetail(AppLocalizations l10n, _OrchestratorStep step) {
  final fields = step.safeFields;
  switch (step.action) {
    case AgentOrchestratorProgress.retrying:
      final target = _safeLine(fields['target']?.toString(), maxChars: 40);
      final attempt = fields['nextAttempt'] ?? fields['attempt'];
      if (target != null && attempt != null) {
        return l10n.agentRunRetryingDetail(attempt.toString(), target);
      }
      if (attempt != null) {
        return l10n.agentRunAttemptDetail(attempt.toString());
      }
      return null;
    case AgentOrchestratorProgress.waitingForPermission:
      final category = agentPermissionCategoryFromJson(
        fields['category']?.toString(),
      );
      return category == null ? null : _categoryLabel(l10n, category);
    case AgentOrchestratorProgress.waitingForBrowserRecovery:
      final reason = AgentBrowserBlockedReason.fromJson(
        fields['browser_recovery_reason'],
      );
      return reason == null ? null : _browserRecoveryReasonLabel(l10n, reason);
    case AgentOrchestratorProgress.completed:
      final iterations = fields['toolIterations'];
      if (iterations != null) {
        return l10n.agentRunToolIterations(iterations.toString());
      }
      return null;
    case 'tool_iteration_limit':
      final max = fields['maxToolIterations'];
      final parsedMax = max == null ? null : int.tryParse('$max');
      if (parsedMax != null) return l10n.toolIterationLimitReached(parsedMax);
      return null;
    default:
      final category = agentPermissionCategoryFromJson(
        fields['category']?.toString(),
      );
      if (category != null) return _categoryLabel(l10n, category);
      final count = fields['toolCallCount'] ?? fields['resultCharCount'];
      if (count != null) return l10n.agentRunCountDetail(count.toString());
      return null;
  }
}

String? _orchestratorActionLabel(AppLocalizations l10n, String? action) {
  return switch (action) {
    AgentOrchestratorProgress.planning => l10n.agentProgressPlanning,
    AgentOrchestratorProgress.readingFile => l10n.agentProgressReadingFile,
    AgentOrchestratorProgress.searchingWeb => l10n.agentProgressSearchingWeb,
    AgentOrchestratorProgress.fetchingUrl => l10n.agentProgressFetchingUrl,
    AgentOrchestratorProgress.writingArtifact =>
      l10n.agentProgressWritingArtifact,
    AgentOrchestratorProgress.verifying => l10n.agentProgressVerifying,
    AgentOrchestratorProgress.waitingForPermission =>
      l10n.agentProgressWaitingForPermission,
    AgentOrchestratorProgress.waitingForBrowserRecovery =>
      l10n.agentBrowserRecoveryStatus,
    AgentOrchestratorProgress.retrying => l10n.agentProgressRetrying,
    AgentOrchestratorProgress.cancelling => l10n.agentProgressCancelling,
    AgentOrchestratorProgress.completed => l10n.agentProgressCompleted,
    AgentOrchestratorProgress.failed => l10n.agentProgressFailed,
    AgentOrchestratorProgress.cancelled => l10n.agentProgressCancelled,
    AgentOrchestratorProgress.interrupted => l10n.agentProgressInterrupted,
    _ => null,
  };
}

String? _deepResearchTitle(AppLocalizations l10n, String? kind) {
  return switch (kind) {
    'starting' => l10n.deepResearchProgressStarting,
    'plan_created' => l10n.deepResearchProgressPlanCreated,
    'round_started' => l10n.deepResearchProgressRoundStarted,
    'source_gathering' => l10n.deepResearchProgressSourceGathering,
    'evaluation_started' => l10n.deepResearchProgressEvaluationStarted,
    'evaluation_completed' => l10n.deepResearchProgressEvaluationCompleted,
    'synthesis_started' => l10n.deepResearchProgressSynthesisStarted,
    'queries_started' => l10n.deepResearchProgressQueriesStarted,
    'web_search_started' => l10n.deepResearchProgressWebSearchStarted,
    'web_search_completed' => l10n.deepResearchProgressWebSearchCompleted,
    'source_reading_started' => l10n.deepResearchProgressSourceReadingStarted,
    'extraction_started' => l10n.deepResearchProgressExtractionStarted,
    'topic_completed' => l10n.deepResearchProgressTopicCompleted,
    'completed' => l10n.deepResearchProgressCompleted,
    'cancelled' => l10n.deepResearchProgressCancelled,
    'no_result' => l10n.deepResearchProgressNoResult,
    'failed' => l10n.deepResearchProgressFailed,
    _ => null,
  };
}

String? _deepResearchDetail(AppLocalizations l10n, _DeepResearchStep step) {
  final topicCount = step.intField('topicCount');
  final maxRounds = step.intField('maxRounds');
  final round = step.intField('round');
  final sourceCount = step.intField('sourceCount');
  final queryCount = step.intField('queryCount');
  final confidence = step.intField('confidence');
  final gapCount = step.intField('gapCount');
  final wordCount = step.intField('wordCount');
  final stepCount = step.intField('stepCount');
  final roundCount = step.intField('roundCount');

  return switch (step.kind) {
    'plan_created' when topicCount != null && maxRounds != null =>
      l10n.deepResearchProgressPlanDetail(topicCount, maxRounds),
    'round_started' => _joinDetails([
      if (round != null && maxRounds != null)
        l10n.deepResearchProgressRoundDetail(round, maxRounds),
      if (topicCount != null) l10n.deepResearchProgressTopicsQueued(topicCount),
    ]),
    'source_gathering' when topicCount != null =>
      l10n.deepResearchProgressProcessingTopics(topicCount),
    'evaluation_started' when sourceCount != null =>
      l10n.deepResearchProgressSourcesGathered(sourceCount),
    'evaluation_completed' when confidence != null && gapCount != null =>
      l10n.deepResearchProgressConfidenceGaps(confidence, gapCount),
    'synthesis_started' when sourceCount != null =>
      l10n.deepResearchProgressSourcesReady(sourceCount),
    'web_search_started' when queryCount != null =>
      l10n.deepResearchProgressQueryCount(queryCount),
    'web_search_completed' when sourceCount != null =>
      l10n.deepResearchProgressCandidateSources(sourceCount),
    'source_reading_started' when sourceCount != null =>
      l10n.deepResearchProgressSourceCount(sourceCount),
    'extraction_started' when sourceCount != null =>
      l10n.deepResearchProgressSourceCount(sourceCount),
    'topic_completed' when sourceCount != null && wordCount != null =>
      l10n.deepResearchProgressTopicSummary(sourceCount, wordCount),
    'completed'
        when roundCount != null && sourceCount != null && confidence != null =>
      l10n.deepResearchProgressCompletionStats(
        roundCount,
        sourceCount,
        confidence,
      ),
    'completed' when stepCount != null && sourceCount != null =>
      l10n.deepResearchProgressStepsSourcesDetail(stepCount, sourceCount),
    _ => _joinDetails([
      if (round != null && maxRounds != null)
        l10n.deepResearchProgressRoundDetail(round, maxRounds),
      if (sourceCount != null)
        l10n.deepResearchProgressSourceCount(sourceCount),
    ]),
  };
}

String? _joinDetails(List<String> parts) {
  final present = parts.where((part) => part.trim().isNotEmpty).toList();
  if (present.isEmpty) return null;
  return present.join(', ');
}

String? _fileOperationDetail(
  AppLocalizations l10n,
  _FileOperationAudit operation,
) {
  final sourceName = _fileOperationName(operation, 'source_file_name');
  final targetName = _fileOperationName(operation, 'target_file_name');
  final fileName = _fileOperationName(operation, 'file_name');
  final nameDetail =
      sourceName != null && targetName != null && sourceName != targetName
      ? l10n.agentFileOperationFromTo(sourceName, targetName)
      : targetName ?? fileName ?? sourceName;
  final mode = operation.stringField('mode');
  final revisionDetail = _fileOperationRevisionDetail(l10n, operation);
  return _joinDetails([
    ?nameDetail,
    if (mode != null) l10n.agentFileOperationMode(_safeActionLabel(mode)),
    ?revisionDetail,
  ]);
}

String? _fileOperationName(_FileOperationAudit operation, String key) {
  final value = operation.stringField(key);
  if (value == null) return null;
  return _safeLine(value, maxChars: 120);
}

String? _fileOperationRevisionDetail(
  AppLocalizations l10n,
  _FileOperationAudit operation,
) {
  final current = operation.intField('current_revision');
  final previous =
      operation.intField('previous_revision') ??
      operation.intField('source_revision') ??
      operation.intField('base_revision');
  if (previous != null && current != null && previous != current) {
    return l10n.agentFileOperationRevisionChange(
      previous.toString(),
      current.toString(),
    );
  }
  final revision =
      current ??
      operation.intField('target_revision') ??
      operation.intField('expected_revision') ??
      operation.intField('target_expected_revision') ??
      operation.intField('source_expected_revision');
  if (revision == null) return null;
  return l10n.agentFileOperationRevision(revision.toString());
}

String? _fileOperationRecoveryHint(
  AppLocalizations l10n,
  _FileOperationAudit operation,
) {
  return switch (operation.stringField('recovery_hint_key')) {
    'revision_conflict' => l10n.agentFileOperationRecoveryRevisionConflict,
    'file_not_found' => l10n.agentFileOperationRecoveryMissingFile,
    'permission_denied' => l10n.agentFileOperationRecoveryPermissionDenied,
    'unsupported_operation' =>
      l10n.agentFileOperationRecoveryUnsupportedOperation,
    _ => null,
  };
}

String _categoryLabel(AppLocalizations l10n, AgentPermissionCategory category) {
  return agentPermissionCategoryLabel(l10n, category);
}

String _categoryDescription(
  AppLocalizations l10n,
  AgentPermissionCategory category,
) {
  return agentPermissionCategoryDescription(l10n, category);
}

String? _browserWebStepDetail(AppLocalizations l10n, _AuditStep audit) {
  final capability = audit.capabilityName;
  if (capability == null ||
      (!capability.startsWith('agent_browser_') &&
          !capability.startsWith('agent_web_') &&
          capability != 'agent_fetch_url')) {
    return null;
  }
  final host = _safeLine(audit.stringField('host'), maxChars: 160);
  if (host == null) return null;
  final rawPath = audit.stringField('path')?.split(RegExp(r'[?#]')).first;
  final path = _boundedBrowserPath(rawPath);
  final location = path == null || path == '/' ? host : '$host$path';
  final action = capability.startsWith('agent_browser_')
      ? _safeAuditToken(
          audit.stringField('action_type') ?? audit.stringField('action_name'),
        )
      : null;
  return action == null ? location : '$location · $action';
}

String? _boundedBrowserPath(String? value) {
  final path = value?.trim();
  if (path == null || path.isEmpty || !path.startsWith('/')) return null;
  const maxChars = 48;
  return path.length <= maxChars ? path : '${path.substring(0, maxChars - 1)}…';
}

String? _capabilityLabel(AppLocalizations l10n, String? capability) {
  final value = _safeLine(capability, maxChars: 80);
  if (value == null) return null;
  return switch (value) {
    'agent_workspace_create_text_artifact' =>
      l10n.agentCapabilityWorkspaceCreateArtifact,
    _ => agentCapabilityLabel(l10n, value),
  };
}

String _safeActionLabel(String value) {
  final normalized = value
      .replaceAll(RegExp(r'^agent_'), '')
      .replaceAll(RegExp(r'[_-]+'), ' ')
      .trim();
  if (normalized.isEmpty) return value;
  return normalized[0].toUpperCase() + normalized.substring(1);
}

String? _safeLine(String? value, {int maxChars = 220}) {
  final raw = value?.trim();
  if (raw == null || raw.isEmpty) return null;
  if (_looksLikeJson(raw)) return null;
  final firstLine = raw.split(RegExp(r'[\r\n]+')).first.trim();
  if (_looksLikeHostPath(firstLine)) return null;
  if (firstLine.isEmpty ||
      firstLine.startsWith('#0') ||
      firstLine.startsWith('at ')) {
    return null;
  }
  final collapsed = firstLine
      .replaceAll(RegExp(r'[\x00-\x1F]+'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (collapsed.isEmpty) return null;
  return collapsed.length <= maxChars
      ? collapsed
      : '${collapsed.substring(0, maxChars - 1)}...';
}

bool _looksLikeJson(String value) {
  final trimmed = value.trimLeft();
  return trimmed.startsWith('{') || trimmed.startsWith('[');
}

bool _looksLikeHostPath(String value) {
  return RegExp(
    r'(^|[\s"\(])([A-Za-z]:\\|\\\\|/Users/|/home/|/var/|/tmp/)',
  ).hasMatch(value);
}

bool _isArtifactWritingStep(AgentRunStep step) {
  final orchestrator = _OrchestratorStep.from(step);
  if (orchestrator?.action == AgentOrchestratorProgress.writingArtifact) {
    return true;
  }
  final audit = _AuditStep.from(step);
  if (audit?.category == AgentPermissionCategory.workspaceArtifactWrite) {
    return true;
  }
  return step.capability == 'agent_workspace_create_artifact' ||
      step.capability == 'agent_workspace_create_text_artifact';
}

String _formatDateTime(BuildContext context, DateTime value) {
  final local = value.toLocal();
  final material = MaterialLocalizations.of(context);
  final media = MediaQuery.maybeOf(context);
  final time = material.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: media?.alwaysUse24HourFormat ?? false,
  );
  return '${material.formatShortDate(local)} $time';
}

String _formatDuration(Duration value) {
  return formatAgentRunDuration(value);
}
