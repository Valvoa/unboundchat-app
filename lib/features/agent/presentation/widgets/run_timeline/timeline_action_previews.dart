// SPDX-License-Identifier: MIT
part of '../agent_run_timeline.dart';

String? _uploadReviewValue(Map<String, dynamic> context, String kind) {
  final encoded = StringBuffer();
  for (var index = 0; index < 8; index++) {
    final value = context['upload_${kind}_$index'];
    if (value == null) break;
    if (value is! String || value.isEmpty || value.length > 160) return null;
    encoded.write(value);
  }
  if (encoded.isEmpty) return null;
  try {
    final value = utf8.decode(
      base64Url.decode(base64Url.normalize('$encoded')),
    );
    if (value.isEmpty || RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
      return null;
    }
    if (kind == 'name') {
      return value.length <= 200 && !value.contains(RegExp(r'[\\/]'))
          ? value
          : null;
    }
    final uri = Uri.tryParse(value);
    return uri != null &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.host.isNotEmpty &&
            uri.userInfo.isEmpty &&
            uri.origin == value
        ? value
        : null;
  } on FormatException catch (error) {
    AppLogger.instance.event(
      LogEvents.agentExternalActionGuardObserved,
      fields: {
        'action': LogValue.token('browser_upload'),
        'status': LogValue.token('preview_unavailable'),
        'errorRuntimeType': LogValue.errorType(error),
      },
    );
    return null;
  }
}

class _BrowserSubmitPreviewSection extends StatelessWidget {
  const _BrowserSubmitPreviewSection({required this.draft});

  final AgentExternalActionDraft draft;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final host = _externalActionContextString(draft.context, 'host');
    final fieldCount =
        _externalActionContextInt(draft.context, 'form_field_count') ?? 0;
    final sensitiveFieldCount =
        _externalActionContextInt(draft.context, 'sensitive_field_count') ?? 0;
    final currentValueCount =
        _externalActionContextInt(draft.context, 'current_value_count') ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (host != null)
          _ExternalActionSummaryLine(
            label: l10n.agentBrowserSubmitPageHostLabel(host),
          ),
        _ExternalActionSummaryLine(
          label: l10n.agentBrowserSubmitActionLabel(draft.targetSummary),
        ),
        _ExternalActionSummaryLine(
          label: l10n.agentBrowserSubmitFormSummaryLabel(
            fieldCount,
            sensitiveFieldCount,
            currentValueCount,
          ),
        ),
        _ExternalActionSummaryLine(
          label: l10n.agentBrowserSubmitConsequenceLabel(
            _browserSubmitConsequenceLabel(l10n, draft),
          ),
        ),
        if (draft.actionType == AgentExternalActionType.paymentSubmit)
          _ExternalActionSummaryLine(
            label: l10n.agentBrowserSubmitPaymentCredentialPolicy,
          ),
      ],
    );
  }
}

class _EmailSendRepeatQuestion extends StatelessWidget {
  const _EmailSendRepeatQuestion();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: _ExternalActionSummaryLine(
        label: AppLocalizations.of(context)!.agentEmailSendRepeatQuestion,
        essential: true,
      ),
    );
  }
}

class _GmailDraftPreviewSection extends StatelessWidget {
  const _GmailDraftPreviewSection({
    required this.preview,
    required this.draft,
    this.fullFacts = false,
  });

  final AsyncValue<AgentEmailProviderDraftPreview> preview;
  final AgentExternalActionDraft draft;

  /// Shows the whole email as a record, without the text about confirming.
  final bool fullFacts;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final isSend = draft.actionType == AgentExternalActionType.emailSend;
    return preview.when(
      data: (value) {
        if (fullFacts &&
            value.status != AgentEmailProviderDraftPreviewStatus.ready) {
          return _ExternalActionSummaryLine(
            label: l10n.agentWorkspaceFilesPreviewUnavailable,
          );
        }
        final warning = switch (value.status) {
          AgentEmailProviderDraftPreviewStatus.ready => null,
          AgentEmailProviderDraftPreviewStatus.unavailable =>
            l10n.agentEmailProviderDraftPreviewUnavailable,
          AgentEmailProviderDraftPreviewStatus.stale =>
            l10n.agentEmailProviderDraftPreviewStale,
        };
        final sender = value.senderAccount;
        final recipients = value.recipients;
        final subject = value.subject;
        final bodyPreview = value.bodyPreview;
        final attachments = value.attachments;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!fullFacts)
              _ExternalActionSummaryLine(
                label: isSend
                    ? l10n.agentEmailSendGmailPolicy
                    : l10n.agentEmailProviderDraftGmailPolicy,
              ),
            if (isSend && !fullFacts)
              _ExternalActionSummaryLine(
                label: l10n.agentEmailSendIrreversibleWarning,
              ),
            if (warning != null)
              _ExternalActionSummaryLine(label: warning)
            else
              const SizedBox.shrink(),
            if (sender != null)
              _ExternalActionSummaryLine(
                label: l10n.agentEmailProviderDraftSenderLabel(sender),
                essential: fullFacts,
              ),
            if (recipients != null)
              _ExternalActionSummaryLine(
                label: l10n.agentEmailProviderDraftRecipientsLabel(recipients),
                essential: fullFacts,
              ),
            if (subject != null)
              _ExternalActionSummaryLine(
                label: l10n.agentEmailProviderDraftSubjectLabel(subject),
                essential: fullFacts,
              ),
            if (attachments != null)
              _ExternalActionSummaryLine(
                label: l10n.agentEmailProviderDraftAttachmentsLabel(
                  attachments,
                ),
              ),
            if (bodyPreview != null) ...[
              _ExternalActionSummaryLine(
                label: l10n.agentEmailProviderDraftBodyPreviewLabel,
              ),
              Container(
                width: double.infinity,
                margin: const EdgeInsets.only(bottom: 3),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: context.chroma.chrome.withValues(alpha: 0.55),
                  borderRadius: BorderRadius.circular(PlatformUI.radiusSmall),
                  border: Border.all(color: context.chroma.borderSubtle),
                ),
                child: Text(
                  bodyPreview,
                  maxLines: fullFacts ? null : 3,
                  overflow: fullFacts ? null : TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 11,
                    color: context.chroma.textSecondary,
                    height: 1.35,
                  ),
                ),
              ),
            ],
          ],
        );
      },
      loading: () => _ExternalActionSummaryLine(
        label: l10n.agentEmailProviderDraftPreviewLoading,
      ),
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('timeline_action_previews'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return _ExternalActionSummaryLine(
          label: fullFacts
              ? l10n.agentWorkspaceFilesPreviewUnavailable
              : l10n.agentEmailProviderDraftPreviewUnavailable,
        );
      },
    );
  }
}

class _CalendarActionPreviewSection extends StatelessWidget {
  const _CalendarActionPreviewSection({
    required this.preview,
    required this.actionType,
  });

  final AsyncValue<AgentCalendarProviderActionPreview> preview;
  final AgentExternalActionType actionType;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return preview.when(
      data: (value) {
        final warning = switch (value.status) {
          AgentCalendarProviderActionPreviewStatus.ready => null,
          AgentCalendarProviderActionPreviewStatus.unavailable =>
            l10n.agentCalendarActionPreviewUnavailable,
          AgentCalendarProviderActionPreviewStatus.stale =>
            l10n.agentCalendarActionPreviewStale,
        };
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ExternalActionSummaryLine(
              label: l10n.agentCalendarActionNotificationsPolicy,
            ),
            _ExternalActionSummaryLine(
              label: l10n.agentCalendarActionConsequenceLabel(
                _calendarActionConsequence(l10n, actionType),
              ),
            ),
            if (warning != null)
              _ExternalActionSummaryLine(label: warning)
            else
              const SizedBox.shrink(),
            if (value.account != null)
              _ExternalActionSummaryLine(
                label: l10n.agentCalendarActionAccountLabel(value.account!),
              ),
            if (value.calendar != null)
              _ExternalActionSummaryLine(
                label: l10n.agentCalendarActionCalendarLabel(value.calendar!),
              ),
            if (value.title != null)
              _ExternalActionSummaryLine(
                label: l10n.agentCalendarActionTitleLabel(value.title!),
              ),
            if (value.time != null)
              _ExternalActionSummaryLine(
                label: l10n.agentCalendarActionTimeLabel(value.time!),
              ),
            if (value.attendees != null)
              _ExternalActionSummaryLine(
                label: l10n.agentCalendarActionAttendeesLabel(value.attendees!),
              ),
            if (value.location != null)
              _ExternalActionSummaryLine(
                label: l10n.agentCalendarActionLocationLabel(value.location!),
              ),
          ],
        );
      },
      loading: () => _ExternalActionSummaryLine(
        label: l10n.agentCalendarActionPreviewLoading,
      ),
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('timeline_action_previews'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return _ExternalActionSummaryLine(
          label: l10n.agentCalendarActionPreviewUnavailable,
        );
      },
    );
  }
}

class _ExternalActionSummaryLine extends StatelessWidget {
  const _ExternalActionSummaryLine({
    required this.label,
    this.essential = false,
  });

  final String label;
  final bool essential;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Text(
        label,
        maxLines: essential ? null : 2,
        overflow: essential ? TextOverflow.visible : TextOverflow.ellipsis,
        style: essential
            ? Theme.of(context).textTheme.bodyMedium!.copyWith(
                color: context.chroma.textPrimary,
              )
            : TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 11,
                color: context.chroma.textTertiary,
                height: 1.3,
              ),
      ),
    );
  }
}
