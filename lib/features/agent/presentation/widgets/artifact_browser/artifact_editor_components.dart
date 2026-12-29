// SPDX-License-Identifier: MIT
part of '../agent_artifact_browser_sheet.dart';

class _ContactPickerButton extends StatelessWidget {
  const _ContactPickerButton({
    super.key,
    required this.tooltip,
    required this.onPressed,
  });

  final String tooltip;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: tooltip,
      child: Tooltip(
        message: tooltip,
        child: IconButton.filledTonal(
          style: IconButton.styleFrom(
            backgroundColor: context.chroma.accentContainer,
            foregroundColor: context.chroma.accentInk,
          ),
          onPressed: onPressed,
          icon: const Icon(AppIcons.person, size: 18),
          visualDensity: VisualDensity.compact,
        ),
      ),
    );
  }
}

class _ContactRecipientPickerSheet extends ConsumerStatefulWidget {
  const _ContactRecipientPickerSheet();

  static Future<String?> show({required BuildContext context}) {
    return showAppSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) =>
          const SafeArea(top: false, child: _ContactRecipientPickerSheet()),
    );
  }

  @override
  ConsumerState<_ContactRecipientPickerSheet> createState() =>
      _ContactRecipientPickerSheetState();
}

class _ContactRecipientPickerSheetState
    extends ConsumerState<_ContactRecipientPickerSheet> {
  late final TextEditingController _queryController;
  GoogleContactRecipientResolution? _resolution;
  bool _loading = false;
  bool _searched = false;
  bool _failed = false;
  int _searchGeneration = 0;
  ConnectorMetadataSyncCancellationToken? _searchCancellation;

  void _cancelSearch() {
    final cancellation = _searchCancellation;
    if (cancellation == null) return;
    cancellation.cancel();
    _searchCancellation = null;
    AppLogger.instance.event(
      LogEvents.agentContactRecipientResolutionCancelled,
      fields: {'generation': LogValue.count(_searchGeneration)},
    );
  }

  @override
  void initState() {
    super.initState();
    _queryController = TextEditingController();
  }

  @override
  void dispose() {
    _cancelSearch();
    _searchGeneration++;
    _queryController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentContactPickerSheet),
      container: true,
      label: l10n.googleConnectorProductContacts,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.72,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
              child: Row(
                children: [
                  Icon(
                    AppIcons.person,
                    size: 18,
                    color: context.chroma.textSecondary,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      l10n.googleConnectorProductContacts,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontWeight: FontWeight.w700,
                        fontSize: 15,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: l10n.cancel,
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(AppIcons.close, size: 18),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Padding(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey(
                        ScenarioKeys.agentContactPickerSearchField,
                      ),
                      controller: _queryController,
                      textInputAction: TextInputAction.search,
                      onSubmitted: (_) => _search(),
                      decoration: InputDecoration(
                        labelText: l10n.search,
                        filled: true,
                        fillColor: context.chroma.chrome,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(AppRadius.s),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  IconButton.filled(
                    style: IconButton.styleFrom(
                      backgroundColor: context.chroma.accent,
                      foregroundColor: context.chroma.onAccent,
                    ),
                    key: const ValueKey(
                      ScenarioKeys.agentContactPickerSearchButton,
                    ),
                    tooltip: l10n.search,
                    onPressed: _loading ? null : _search,
                    icon: _loading
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: context.chroma.textPrimary,
                            ),
                          )
                        : const Icon(AppIcons.search, size: 18),
                  ),
                ],
              ),
            ),
            Flexible(child: _results(l10n)),
          ],
        ),
      ),
    );
  }

  Widget _results(AppLocalizations l10n) {
    if (_loading) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(
            l10n.loading,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              color: context.chroma.textSecondary,
            ),
          ),
        ),
      );
    }
    if (_failed) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(
            l10n.failed,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              color: context.chroma.textSecondary,
            ),
          ),
        ),
      );
    }
    final candidates =
        _resolution?.candidates ?? const <GoogleContactRecipientCandidate>[];
    if (_searched && candidates.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(
            l10n.noResultsFound,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              color: context.chroma.textSecondary,
            ),
          ),
        ),
      );
    }
    return ListView.separated(
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
      itemCount: candidates.length,
      separatorBuilder: (_, _) =>
          Divider(height: 1, color: context.chroma.borderSubtle),
      itemBuilder: (_, index) {
        final candidate = candidates[index];
        return Padding(
          key: ValueKey(
            '${ScenarioKeys.agentContactPickerCandidatePrefix}.$index',
          ),
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.m),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                candidate.displayName,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  color: context.chroma.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.s),
              Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.s,
                children: [
                  for (
                    var emailIndex = 0;
                    emailIndex < candidate.emailAliases.length;
                    emailIndex++
                  )
                    OutlinedButton(
                      key: ValueKey(
                        '${ScenarioKeys.agentContactPickerEmailPrefix}.'
                        '$index.$emailIndex',
                      ),
                      onPressed: () => Navigator.pop(
                        context,
                        candidate.emailAliases[emailIndex],
                      ),
                      child: Text(candidate.emailAliases[emailIndex]),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _search() async {
    _cancelSearch();
    final generation = ++_searchGeneration;
    final cancellation = ConnectorMetadataSyncCancellationToken();
    _searchCancellation = cancellation;
    final stopwatch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.agentContactRecipientResolutionStarted,
      fields: {'generation': LogValue.count(generation)},
    );
    final query = _queryController.text;
    setState(() {
      _loading = true;
      _searched = true;
      _failed = false;
    });
    try {
      final result = await ref
          .read(googleContactRecipientResolverProvider)
          .resolve(
            GoogleContactRecipientResolutionRequest(
              query: query,
              maxResults: 10,
              cancellationToken: cancellation,
            ),
          );
      if (!mounted || generation != _searchGeneration) return;
      AppLogger.instance.event(
        LogEvents.agentContactRecipientResolutionOk,
        fields: {
          'generation': LogValue.count(generation),
          'count': LogValue.count(result.candidates.length),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      _searchCancellation = null;
      setState(() {
        _resolution = result;
        _failed = false;
      });
    } catch (error) {
      // Cancellation is logged by the retiring owner; stale failures cannot
      // replace the current query's results or its loading state.
      if (cancellation.isCancelled) return;
      _searchCancellation = null;
      AppLogger.instance.event(
        LogEvents.agentContactRecipientResolutionFailed,
        fields: {
          'generation': LogValue.count(generation),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
      );
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _resolution = null;
        _failed = true;
      });
    } finally {
      if (mounted && generation == _searchGeneration) {
        setState(() {
          _loading = false;
        });
      }
    }
  }
}

class _CalendarEventDraftEditorHeader extends StatelessWidget {
  const _CalendarEventDraftEditorHeader({
    required this.entry,
    required this.onExport,
    required this.onClose,
  });

  final AgentArtifactEntry entry;
  final VoidCallback onExport;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
      child: Row(
        children: [
          Icon(AppIcons.calendarToday, size: 18, color: context.chroma.accent),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.agentCalendarEventDraftEditorTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${l10n.agentEmailDraftEditorSubtitle} . ${entry.fileName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          Semantics(
            button: true,
            label: l10n.agentArtifactsExportSemantic(entry.fileName),
            child: IconButton(
              tooltip: l10n.export,
              onPressed: onExport,
              icon: Icon(
                AppIcons.downloadOutlined,
                color: context.chroma.accent,
                size: 18,
              ),
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClose,
            icon: Icon(AppIcons.close, color: context.chroma.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _CalendarEventDraftBoundaryNote extends StatelessWidget {
  const _CalendarEventDraftBoundaryNote();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.successContainer,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(
          color: context.chroma.success.withValues(alpha: 0.30),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            AppIcons.shieldOutlined,
            size: 16,
            color: context.chroma.success,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              l10n.agentCalendarEventDraftLocalBoundary,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textSecondary,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _CalendarEventDraftValidationSummary extends StatelessWidget {
  const _CalendarEventDraftValidationSummary({required this.validation});

  final AgentCalendarEventDraftValidation validation;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(
        ScenarioKeys.agentCalendarEventDraftValidationSummary,
      ),
      container: true,
      label: l10n.agentCalendarEventDraftInvalid,
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.dangerContainer,
          borderRadius: BorderRadius.circular(AppRadius.s),
          border: Border.all(
            color: context.chroma.danger.withValues(alpha: 0.30),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.agentCalendarEventDraftInvalid,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            ...validation.issues.map(
              (issue) => Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  _calendarEventDraftValidationLabel(l10n, issue),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textSecondary,
                    height: 1.3,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CalendarEventDraftLoadFailed extends StatelessWidget {
  const _CalendarEventDraftLoadFailed({required this.fileName});

  final String fileName;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          AppIcons.warningAmberOutlined,
          size: 22,
          color: context.chroma.warning,
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.agentCalendarEventDraftLoadFailed,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: context.chroma.textPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          fileName,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 12,
            color: context.chroma.textTertiary,
          ),
        ),
      ],
    );
  }
}

class _EmailDraftEditorHeader extends StatelessWidget {
  const _EmailDraftEditorHeader({
    required this.entry,
    required this.onExport,
    required this.onClose,
  });

  final AgentArtifactEntry entry;
  final VoidCallback onExport;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 8, 10),
      child: Row(
        children: [
          Icon(AppIcons.emailOutlined, size: 18, color: context.chroma.accent),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l10n.agentEmailDraftEditorTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${l10n.agentEmailDraftEditorSubtitle} . ${entry.fileName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
            ),
          ),
          Semantics(
            button: true,
            label: l10n.agentArtifactsExportSemantic(entry.fileName),
            child: IconButton(
              tooltip: l10n.export,
              onPressed: onExport,
              icon: Icon(
                AppIcons.downloadOutlined,
                color: context.chroma.accent,
                size: 18,
              ),
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClose,
            icon: Icon(AppIcons.close, color: context.chroma.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _EmailDraftBoundaryNote extends StatelessWidget {
  const _EmailDraftBoundaryNote();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Container(
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.warningContainer,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(
          color: context.chroma.warning.withValues(alpha: 0.30),
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            AppIcons.shieldOutlined,
            size: 16,
            color: context.chroma.warning,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              l10n.agentEmailDraftLocalBoundary,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textSecondary,
                height: 1.35,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _EmailDraftValidationSummary extends StatelessWidget {
  const _EmailDraftValidationSummary({required this.validation});

  final AgentEmailDraftValidation validation;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentEmailDraftValidationSummary),
      container: true,
      label: l10n.agentEmailDraftInvalid,
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.m),
        decoration: BoxDecoration(
          color: context.chroma.dangerContainer,
          borderRadius: BorderRadius.circular(AppRadius.s),
          border: Border.all(
            color: context.chroma.danger.withValues(alpha: 0.30),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.agentEmailDraftInvalid,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w700,
                color: context.chroma.textPrimary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            ...validation.issues.map(
              (issue) => Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  _emailDraftValidationLabel(l10n, issue),
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textSecondary,
                    height: 1.3,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmailDraftLoadFailed extends StatelessWidget {
  const _EmailDraftLoadFailed({required this.fileName});

  final String fileName;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          AppIcons.warningAmberOutlined,
          size: 22,
          color: context.chroma.warning,
        ),
        const SizedBox(height: AppSpacing.s),
        Text(
          l10n.agentEmailDraftLoadFailed,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 13,
            fontWeight: FontWeight.w700,
            color: context.chroma.textPrimary,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          fileName,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontFamily: AppTypography.fontFamily,
            fontSize: 12,
            color: context.chroma.textTertiary,
          ),
        ),
      ],
    );
  }
}

class _AttachmentList extends StatelessWidget {
  const _AttachmentList({required this.attachments});

  final List<AgentEmailDraftAttachmentMetadata> attachments;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentEmailDraftAttachmentList),
      container: true,
      label: l10n.agentEmailDraftAttachmentsLabel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.agentEmailDraftAttachmentsLabel,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: context.chroma.textPrimary,
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          if (attachments.isEmpty)
            Text(
              l10n.agentEmailDraftNoAttachments,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 12,
                color: context.chroma.textTertiary,
              ),
            )
          else
            ...attachments.indexed.map((entry) {
              final index = entry.$1;
              final attachment = entry.$2;
              final title =
                  attachment.fileName ??
                  l10n.agentEmailDraftAttachmentFallback(index + 1);
              final details = [
                if (attachment.mimeType != null) attachment.mimeType!,
                if (attachment.sizeBytes != null)
                  _formatBytes(attachment.sizeBytes!),
              ].join(' . ');
              return Container(
                margin: const EdgeInsets.only(bottom: AppSpacing.s),
                padding: const EdgeInsets.all(AppSpacing.m),
                decoration: BoxDecoration(
                  color: context.chroma.chrome,
                  borderRadius: BorderRadius.circular(AppRadius.s),
                  border: Border.all(color: context.chroma.borderSubtle),
                ),
                child: Row(
                  children: [
                    Icon(
                      AppIcons.attachFile,
                      size: 16,
                      color: context.chroma.textTertiary,
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: AppTypography.fontFamily,
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          if (details.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              details,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: AppTypography.fontFamily,
                                fontSize: 11,
                                color: context.chroma.textTertiary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              );
            }),
        ],
      ),
    );
  }
}
