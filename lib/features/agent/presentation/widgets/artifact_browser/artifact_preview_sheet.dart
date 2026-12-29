// SPDX-License-Identifier: MIT
part of '../agent_artifact_browser_sheet.dart';

class _ArtifactPreviewSheet extends ConsumerStatefulWidget {
  const _ArtifactPreviewSheet({required this.runId, required this.preview});

  final int runId;
  final AgentArtifactPreview preview;

  @override
  ConsumerState<_ArtifactPreviewSheet> createState() =>
      _ArtifactPreviewSheetState();
}

class _ArtifactPreviewSheetState extends ConsumerState<_ArtifactPreviewSheet> {
  bool _rendered = true;
  String? _selectedText;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final preview = widget.preview;
    final text = preview.text;
    final entry = preview.entry;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentArtifactPreviewSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.78,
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
                    entry.canPreview
                        ? AppIcons.visibilityOutlined
                        : AppIcons.infoOutline,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          entry.canPreview
                              ? l10n.agentArtifactsPreviewTitle
                              : l10n.agentArtifactsDetailsTitle,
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
                          entry.fileName,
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
                  if (text != null) ...[
                    Semantics(
                      button: true,
                      label: _rendered
                          ? l10n.agentArtifactsShowRaw
                          : l10n.agentArtifactsShowRendered,
                      child: IconButton(
                        key: const ValueKey(
                          ScenarioKeys.agentArtifactPreviewRenderToggle,
                        ),
                        tooltip: _rendered
                            ? l10n.agentArtifactsShowRaw
                            : l10n.agentArtifactsShowRendered,
                        onPressed: () => setState(() {
                          _rendered = !_rendered;
                          _selectedText = null;
                        }),
                        icon: Icon(
                          _rendered
                              ? AppIcons.code
                              : AppIcons.visibilityOutlined,
                          color: context.chroma.accent,
                          size: 18,
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: l10n.copy,
                      child: IconButton(
                        key: const ValueKey(
                          ScenarioKeys.agentArtifactPreviewCopyButton,
                        ),
                        tooltip: l10n.copy,
                        onPressed: () => _copy(context),
                        icon: Icon(
                          AppIcons.copy,
                          color: context.chroma.accent,
                          size: 18,
                        ),
                      ),
                    ),
                    Semantics(
                      button: true,
                      label: l10n.agentArtifactsQuoteInChat,
                      child: IconButton(
                        key: const ValueKey(
                          ScenarioKeys.agentArtifactPreviewQuoteButton,
                        ),
                        tooltip: l10n.agentArtifactsQuoteInChat,
                        onPressed: () => _quoteInChat(context),
                        icon: Icon(
                          AppIcons.formatQuote,
                          color: context.chroma.accent,
                          size: 18,
                        ),
                      ),
                    ),
                  ],
                  Semantics(
                    button: true,
                    label: l10n.agentArtifactsExportSemantic(entry.fileName),
                    child: Builder(
                      builder: (exportContext) => IconButton(
                        key: const ValueKey(
                          ScenarioKeys.agentArtifactPreviewExportButton,
                        ),
                        tooltip: l10n.export,
                        onPressed: () => _export(exportContext, ref),
                        icon: Icon(
                          AppIcons.downloadOutlined,
                          color: context.chroma.accent,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: MaterialLocalizations.of(
                      context,
                    ).closeButtonTooltip,
                    onPressed: () => Navigator.pop(context),
                    icon: Icon(
                      AppIcons.close,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.all(AppSpacing.l),
                children: [
                  Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    children: [
                      if (entry.isGenerated)
                        _InfoPill(label: l10n.agentArtifactsGenerated),
                      _InfoPill(
                        label: _previewKindLabel(l10n, preview.previewKind),
                        kind: preview.previewKind,
                      ),
                      _InfoPill(
                        label: l10n.agentRunFileSize(
                          _formatBytes(entry.fileSize),
                        ),
                      ),
                      if (preview.isTruncated)
                        _InfoPill(
                          label: l10n.agentArtifactsPreviewTruncated,
                          kind: AgentArtifactPreviewKind.unsupported,
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.m),
                  if (text == null)
                    _ArtifactRendererFrame(
                      child: _UnsupportedState(entry: entry),
                    )
                  else if (!_rendered)
                    _RawArtifactText(
                      text: text,
                      onSelectionChanged: (selection, cause) =>
                          _rememberTextSelection(
                            selection,
                            cause,
                            displayedText: text,
                          ),
                    )
                  else
                    _renderPreview(context, preview),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _renderPreview(BuildContext context, AgentArtifactPreview preview) {
    final text = preview.text!;
    final content = switch (preview.previewKind) {
      AgentArtifactPreviewKind.markdown ||
      AgentArtifactPreviewKind.emailDraft ||
      AgentArtifactPreviewKind.calendarEventDraft => SelectionArea(
        onSelectionChanged: (selection) {
          _selectedText = selection?.plainText;
        },
        child: GptMarkdown(
          text,
          style: TextStyle(
            color: context.chroma.textPrimary,
            fontSize: 14,
            height: 1.5,
          ),
          imageBuilder: buildMarkdownImage,
          codeBuilder: (_, language, code, closed) =>
              CodeBubble(language: language, code: code),
        ),
      ),
      AgentArtifactPreviewKind.csv ||
      AgentArtifactPreviewKind.officeSpreadsheet => SelectionArea(
        onSelectionChanged: (selection) {
          _selectedText = selection?.plainText;
        },
        child: _ArtifactCsvGrid(
          rawText: preview.rawText ?? text,
          sourceWasTruncated: preview.isTruncated,
          onSelectionChanged: _rememberTextSelection,
        ),
      ),
      AgentArtifactPreviewKind.json => SelectionArea(
        onSelectionChanged: (selection) {
          _selectedText = selection?.plainText;
        },
        child: CodeBubble(language: 'json', code: text),
      ),
      _ => _RawArtifactText(
        text: text,
        onSelectionChanged: _rememberTextSelection,
      ),
    };
    return _ArtifactRendererFrame(
      key: const ValueKey(ScenarioKeys.agentArtifactPreviewText),
      child: content,
    );
  }

  void _rememberTextSelection(
    TextSelection selection,
    SelectionChangedCause? _, {
    String? displayedText,
  }) {
    final source = displayedText ?? widget.preview.sourceText ?? '';
    if (!selection.isValid || selection.isCollapsed) {
      _selectedText = null;
      return;
    }
    final start = selection.start.clamp(0, source.length);
    final end = selection.end.clamp(0, source.length);
    _selectedText = source.substring(start, end);
  }

  Future<void> _copy(BuildContext context) async {
    final l10n = AppLocalizations.of(context)!;
    final text = widget.preview.sourceText;
    if (text == null || text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    AppFeedback.success(context, l10n.agentArtifactsCopied);
  }

  void _quoteInChat(BuildContext context) {
    final source = widget.preview.sourceText ?? '';
    final selected = _selectedText?.trim();
    final quoteSource = selected != null && selected.isNotEmpty
        ? selected
        : String.fromCharCodes(source.runes.take(500));
    ref.read(composerInsertProvider.notifier).state = formatArtifactQuote(
      quoteSource,
      widget.preview.entry.fileName,
    );
    final navigator = Navigator.of(context);
    navigator.pop();
    navigator.pop();
  }

  Future<void> _export(BuildContext context, WidgetRef ref) async {
    await _confirmAndExportArtifact(
      context: context,
      ref: ref,
      runId: widget.runId,
      entry: widget.preview.entry,
    );
  }
}

class _ArtifactRendererFrame extends StatelessWidget {
  const _ArtifactRendererFrame({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: child,
    );
  }
}

String formatArtifactQuote(String text, String fileName) {
  final quotedLines = text
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .map((line) => '> $line');
  return '${quotedLines.join('\n')}\n> — $fileName';
}

class _RawArtifactText extends StatelessWidget {
  const _RawArtifactText({
    required this.text,
    required this.onSelectionChanged,
  });

  final String text;
  final SelectionChangedCallback onSelectionChanged;

  @override
  Widget build(BuildContext context) {
    return SelectableText(
      text,
      onSelectionChanged: onSelectionChanged,
      style: AppTypography.mono.copyWith(
        fontSize: 12,
        color: context.chroma.textSecondary,
        height: 1.35,
      ),
    );
  }
}

class _ArtifactCsvGrid extends StatelessWidget {
  const _ArtifactCsvGrid({
    required this.rawText,
    required this.sourceWasTruncated,
    required this.onSelectionChanged,
  });

  static const _maxRows = 100;
  static const _maxColumns = 16;
  static const _cellWidth = 148.0;

  final String rawText;
  final bool sourceWasTruncated;
  final SelectionChangedCallback onSelectionChanged;

  @override
  Widget build(BuildContext context) {
    final allRows = parseAgentArtifactCsv(rawText);
    if (allRows.isEmpty) {
      return _RawArtifactText(
        text: rawText,
        onSelectionChanged: onSelectionChanged,
      );
    }
    final rows = allRows.take(_maxRows).toList(growable: false);
    final columns = rows
        .fold<int>(0, (count, row) => row.length > count ? row.length : count)
        .clamp(1, _maxColumns);
    final locallyTruncated =
        allRows.length > _maxRows || allRows.any((row) => row.length > columns);
    final width = columns * _cellWidth;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (sourceWasTruncated || locallyTruncated) ...[
          _InfoPill(
            label: AppLocalizations.of(context)!.agentArtifactsGridTruncated,
            kind: AgentArtifactPreviewKind.unsupported,
          ),
          const SizedBox(height: AppSpacing.s),
        ],
        SizedBox(
          key: const ValueKey(ScenarioKeys.agentArtifactPreviewGrid),
          height: (rows.length == 1 ? 160.0 : rows.length * 72.0).clamp(
            160.0,
            340.0,
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: width,
              child: Column(
                children: [
                  _CsvRow(row: rows.first, columns: columns, header: true),
                  Expanded(
                    child: SingleChildScrollView(
                      child: Column(
                        children: [
                          for (final row in rows.skip(1))
                            _CsvRow(row: row, columns: columns),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CsvRow extends StatelessWidget {
  const _CsvRow({
    required this.row,
    required this.columns,
    this.header = false,
  });

  final List<String> row;
  final int columns;
  final bool header;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        for (var column = 0; column < columns; column++)
          Container(
            key: header
                ? ValueKey(
                    '${ScenarioKeys.agentArtifactPreviewGridHeader}.$column',
                  )
                : null,
            width: _ArtifactCsvGrid._cellWidth,
            constraints: const BoxConstraints(minHeight: 38),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(
              color: context.chroma.surface,
              border: Border(
                bottom: BorderSide(color: context.chroma.borderSubtle),
              ),
            ),
            child: SelectableText(
              column < row.length ? row[column] : '',
              maxLines: 3,
              style: AppTypography.mono.copyWith(
                fontSize: 11.5,
                fontWeight: FontWeight.w400,
                color: header
                    ? context.chroma.textSecondary
                    : context.chroma.textPrimary,
              ),
            ),
          ),
      ],
    );
  }
}

class _UnsupportedState extends StatelessWidget {
  const _UnsupportedState({required this.entry});

  final AgentArtifactEntry entry;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final details = [
      _previewKindLabel(l10n, entry.previewKind),
      l10n.agentRunFileSize(_formatBytes(entry.fileSize)),
      if (entry.mimeType != null) l10n.agentWorkspaceFilesMime(entry.mimeType!),
    ].join(' . ');
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentArtifactUnsupportedState),
      container: true,
      label: '${l10n.agentArtifactsUnsupportedTitle}. $details',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            AppIcons.infoOutline,
            color: context.chroma.textTertiary,
            size: 22,
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.agentArtifactsUnsupportedTitle,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: context.chroma.textSecondary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.agentArtifactsUnsupportedMessage,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 13,
              color: context.chroma.textTertiary,
              height: 1.35,
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          Text(
            details,
            style: TextStyle(
              fontFamily: AppTypography.fontFamily,
              fontSize: 12,
              color: context.chroma.textDisabled,
              height: 1.3,
            ),
          ),
        ],
      ),
    );
  }
}

class _InfoPill extends StatelessWidget {
  const _InfoPill({required this.label, this.kind});

  final String label;
  final AgentArtifactPreviewKind? kind;

  @override
  Widget build(BuildContext context) {
    final color = switch (kind) {
      AgentArtifactPreviewKind.emailDraft ||
      AgentArtifactPreviewKind.calendarEventDraft => context.chroma.success,
      AgentArtifactPreviewKind.json ||
      AgentArtifactPreviewKind.csv => context.chroma.success,
      AgentArtifactPreviewKind.html ||
      AgentArtifactPreviewKind.markdown ||
      AgentArtifactPreviewKind.pdf ||
      AgentArtifactPreviewKind.officeDocument ||
      AgentArtifactPreviewKind.officePresentation => context.chroma.accent,
      AgentArtifactPreviewKind.officeSpreadsheet => context.chroma.success,
      AgentArtifactPreviewKind.plainText => context.chroma.textTertiary,
      AgentArtifactPreviewKind.unsupported => context.chroma.warning,
      null => context.chroma.accent,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: color.withValues(alpha: 0.32)),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}

void _showExportResult(
  BuildContext context,
  AppLocalizations l10n,
  AgentArtifactTransferResult result,
) {
  final (message, level) = switch (result.status) {
    AgentArtifactTransferStatus.cancelled => (null, null),
    AgentArtifactTransferStatus.completed => (
      l10n.agentArtifactsExported,
      FeedbackLevel.success,
    ),
    // A step was abandoned on the way to the picker: nothing is known about
    // the file, so neither success nor failure may be claimed.
    AgentArtifactTransferStatus.outcomeUnknown => (
      l10n.agentArtifactExportOutcomeUnknown,
      FeedbackLevel.warning,
    ),
    AgentArtifactTransferStatus.failed ||
    AgentArtifactTransferStatus.unavailable => (
      l10n.agentArtifactsExportFailed,
      FeedbackLevel.error,
    ),
  };
  if (message == null || level == null) return;
  AppFeedback.show(context, message: message, level: level);
}

Future<void> _confirmAndExportArtifact({
  required BuildContext context,
  required WidgetRef ref,
  required int runId,
  required AgentArtifactEntry entry,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final confirmed = await _confirmArtifactExport(
    context: context,
    l10n: l10n,
    entry: entry,
  );
  if (confirmed != true || !context.mounted) return;
  // Measure after confirmation in case the viewport changed while it was open.
  final box = context.findRenderObject()! as RenderBox;
  final sharePositionOrigin = box.localToGlobal(Offset.zero) & box.size;
  await _exportArtifact(
    context: context,
    ref: ref,
    l10n: l10n,
    runId: runId,
    entry: entry,
    sharePositionOrigin: sharePositionOrigin,
  );
}

Future<bool?> _confirmArtifactExport({
  required BuildContext context,
  required AppLocalizations l10n,
  required AgentArtifactEntry entry,
}) {
  return showAppDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      key: const ValueKey(ScenarioKeys.agentArtifactExportConfirmDialog),
      backgroundColor: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      title: Text(
        l10n.agentArtifactsExportConfirmTitle,
        style: TextStyle(color: context.chroma.textPrimary),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.agentArtifactsExportConfirmMessage(entry.fileName),
            style: TextStyle(color: context.chroma.textSecondary, height: 1.35),
          ),
          const SizedBox(height: AppSpacing.m),
          _ExportConfirmationDetail(
            label: _previewKindLabel(l10n, entry.previewKind),
          ),
          _ExportConfirmationDetail(
            label: l10n.agentRunFileSize(_formatBytes(entry.fileSize)),
          ),
          if (entry.mimeType != null)
            _ExportConfirmationDetail(
              label: l10n.agentWorkspaceFilesMime(entry.mimeType!),
            ),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.agentArtifactsExportConfirmPrivacy,
            style: TextStyle(
              color: context.chroma.textTertiary,
              fontSize: 12,
              height: 1.35,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: Text(
            l10n.cancel,
            style: TextStyle(color: context.chroma.textSecondary),
          ),
        ),
        FilledButton.icon(
          key: const ValueKey(ScenarioKeys.agentArtifactExportConfirmButton),
          style: FilledButton.styleFrom(
            backgroundColor: context.chroma.accent,
            foregroundColor: context.chroma.onAccent,
          ),
          onPressed: () => Navigator.pop(dialogContext, true),
          icon: const Icon(AppIcons.downloadOutlined, size: 16),
          label: Text(l10n.export),
        ),
      ],
    ),
  );
}

Future<void> _exportArtifact({
  required Rect sharePositionOrigin,
  required BuildContext context,
  required WidgetRef ref,
  required AppLocalizations l10n,
  required int runId,
  required AgentArtifactEntry entry,
}) async {
  // Deliberately not `runGuardedAction`: that would put a deadline on the
  // native save dialog / share sheet, which waits for a human. The controller
  // bounds only its unattended storage read and reports a timeout there as
  // `outcomeUnknown`.
  final AgentArtifactTransferResult result;
  try {
    result = await ref
        .read(agentArtifactsControllerProvider)
        .exportArtifact(
          runId: runId,
          fileId: entry.id,
          dialogTitle: l10n.agentArtifactsExportDialogTitle,
          sharePositionOrigin: sharePositionOrigin,
        );
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.agentArtifactExportFailed,
      fields: {'file': LogValue.ref(LogRef.rowId(entry.id))},
      error: error,
      stackTrace: stackTrace,
    );
    if (!context.mounted) return;
    AppFeedback.error(context, l10n.agentArtifactsExportFailed);
    return;
  }
  if (!context.mounted) return;
  _showExportResult(context, l10n, result);
}

class _ExportConfirmationDetail extends StatelessWidget {
  const _ExportConfirmationDetail({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.check, size: 14, color: context.chroma.accent),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: context.chroma.textSecondary,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _previewKindLabel(AppLocalizations l10n, AgentArtifactPreviewKind kind) {
  return switch (kind) {
    AgentArtifactPreviewKind.emailDraft => l10n.agentArtifactsTypeEmailDraft,
    AgentArtifactPreviewKind.calendarEventDraft =>
      l10n.agentArtifactsTypeCalendarEventDraft,
    AgentArtifactPreviewKind.markdown => l10n.agentArtifactsTypeMarkdown,
    AgentArtifactPreviewKind.plainText => l10n.agentArtifactsTypePlainText,
    AgentArtifactPreviewKind.json => l10n.agentArtifactsTypeJson,
    AgentArtifactPreviewKind.csv => l10n.agentArtifactsTypeCsv,
    AgentArtifactPreviewKind.html => l10n.agentArtifactsTypeHtml,
    AgentArtifactPreviewKind.pdf => l10n.agentArtifactsTypePdf,
    AgentArtifactPreviewKind.officeDocument => l10n.agentArtifactsTypeDocx,
    AgentArtifactPreviewKind.officeSpreadsheet => l10n.agentArtifactsTypeXlsx,
    AgentArtifactPreviewKind.officePresentation => l10n.agentArtifactsTypePptx,
    AgentArtifactPreviewKind.unsupported => l10n.agentArtifactsTypeUnsupported,
  };
}

String _calendarEventDraftDetails(
  AppLocalizations l10n,
  BuildContext context,
  AgentArtifactEntry entry,
) {
  final status = _calendarEventDraftStatusFromJson(entry.draftStatus);
  return [
    l10n.agentArtifactsTypeCalendarEventDraft,
    if (entry.attendeeCount != null)
      l10n.agentCalendarEventDraftAttendeeCount(entry.attendeeCount!),
    if (entry.hasCalendarTarget == true)
      l10n.agentCalendarEventDraftCalendarTargetLabel,
    if (entry.hasSourceContext == true)
      l10n.agentCalendarEventDraftSourceContextLabel,
    if (status != null) _calendarEventDraftStatusLabel(l10n, status),
    l10n.agentArtifactsCreated(_formatDateTime(context, entry.createdAt)),
  ].join(' . ');
}

List<AgentCalendarEventDraftStatus> _calendarEventDraftStatusOptions(
  AgentCalendarEventDraftStatus current,
) {
  final values = <AgentCalendarEventDraftStatus>{
    AgentCalendarEventDraftStatus.editing,
    AgentCalendarEventDraftStatus.ready,
    AgentCalendarEventDraftStatus.archived,
    current,
  }.toList(growable: false);
  values.sort((a, b) => a.index.compareTo(b.index));
  return values;
}

AgentCalendarEventDraftStatus? _calendarEventDraftStatusFromJson(
  String? value,
) {
  if (value == null) return null;
  for (final status in AgentCalendarEventDraftStatus.values) {
    if (status.name == value || status.jsonName == value) return status;
  }
  return null;
}

String _calendarEventDraftStatusLabel(
  AppLocalizations l10n,
  AgentCalendarEventDraftStatus status,
) {
  return switch (status) {
    AgentCalendarEventDraftStatus.editing =>
      l10n.agentCalendarEventDraftStatusEditing,
    AgentCalendarEventDraftStatus.ready =>
      l10n.agentCalendarEventDraftStatusReady,
    AgentCalendarEventDraftStatus.providerEventCreated =>
      l10n.agentCalendarEventDraftStatusProviderEventCreated,
    AgentCalendarEventDraftStatus.archived =>
      l10n.agentCalendarEventDraftStatusArchived,
  };
}

String _emailDraftDetails(
  AppLocalizations l10n,
  BuildContext context,
  AgentArtifactEntry entry,
) {
  final status = _emailDraftStatusFromJson(entry.draftStatus);
  return [
    l10n.agentArtifactsTypeEmailDraft,
    if (entry.recipientCount != null)
      l10n.agentEmailDraftRecipientCount(entry.recipientCount!),
    if (entry.attachmentCount != null)
      l10n.agentEmailDraftAttachmentCount(entry.attachmentCount!),
    if (status != null) _emailDraftStatusLabel(l10n, status),
    l10n.agentArtifactsCreated(_formatDateTime(context, entry.createdAt)),
  ].join(' . ');
}

List<AgentEmailDraftStatus> _emailDraftStatusOptions(
  AgentEmailDraftStatus current,
) {
  final values = <AgentEmailDraftStatus>{
    AgentEmailDraftStatus.editing,
    AgentEmailDraftStatus.ready,
    AgentEmailDraftStatus.archived,
    current,
  }.toList(growable: false);
  values.sort((a, b) => a.index.compareTo(b.index));
  return values;
}

AgentEmailDraftStatus? _emailDraftStatusFromJson(String? value) {
  if (value == null) return null;
  for (final status in AgentEmailDraftStatus.values) {
    if (status.name == value || status.jsonName == value) return status;
  }
  return null;
}

String _emailDraftStatusLabel(
  AppLocalizations l10n,
  AgentEmailDraftStatus status,
) {
  return switch (status) {
    AgentEmailDraftStatus.editing => l10n.agentEmailDraftStatusEditing,
    AgentEmailDraftStatus.ready => l10n.agentEmailDraftStatusReady,
    AgentEmailDraftStatus.providerDraftCreated =>
      l10n.agentEmailDraftStatusProviderDraftCreated,
    AgentEmailDraftStatus.sent => l10n.agentEmailDraftStatusSent,
    AgentEmailDraftStatus.archived => l10n.agentEmailDraftStatusArchived,
  };
}

String _calendarEventDraftValidationLabel(
  AppLocalizations l10n,
  AgentCalendarEventDraftValidationIssue issue,
) {
  return switch (issue) {
    AgentCalendarEventDraftValidationIssue.missingTitle =>
      l10n.agentCalendarEventDraftValidationMissingTitle,
    AgentCalendarEventDraftValidationIssue.invalidTitle =>
      l10n.agentCalendarEventDraftValidationInvalidTitle,
    AgentCalendarEventDraftValidationIssue.missingStartTime =>
      l10n.agentCalendarEventDraftValidationMissingStart,
    AgentCalendarEventDraftValidationIssue.invalidStartTime =>
      l10n.agentCalendarEventDraftValidationInvalidStart,
    AgentCalendarEventDraftValidationIssue.missingEndTime =>
      l10n.agentCalendarEventDraftValidationMissingEnd,
    AgentCalendarEventDraftValidationIssue.invalidEndTime =>
      l10n.agentCalendarEventDraftValidationInvalidEnd,
    AgentCalendarEventDraftValidationIssue.invalidDateRange =>
      l10n.agentCalendarEventDraftValidationInvalidDateRange,
    AgentCalendarEventDraftValidationIssue.invalidTimeZone =>
      l10n.agentCalendarEventDraftValidationInvalidTimeZone,
    AgentCalendarEventDraftValidationIssue.invalidAttendee =>
      l10n.agentCalendarEventDraftValidationInvalidAttendee,
    AgentCalendarEventDraftValidationIssue.tooManyAttendees =>
      l10n.agentCalendarEventDraftValidationTooManyAttendees,
    AgentCalendarEventDraftValidationIssue.invalidLocation ||
    AgentCalendarEventDraftValidationIssue.invalidConferencingNote ||
    AgentCalendarEventDraftValidationIssue.invalidDescription =>
      l10n.agentCalendarEventDraftValidationInvalidText,
    AgentCalendarEventDraftValidationIssue.invalidCalendarTarget =>
      l10n.agentCalendarEventDraftValidationInvalidCalendarTarget,
    AgentCalendarEventDraftValidationIssue.invalidSourceReference =>
      l10n.agentCalendarEventDraftValidationInvalidSourceReference,
  };
}

String _emailDraftValidationLabel(
  AppLocalizations l10n,
  AgentEmailDraftValidationIssue issue,
) {
  return switch (issue) {
    AgentEmailDraftValidationIssue.missingRecipient =>
      l10n.agentEmailDraftValidationMissingRecipient,
    AgentEmailDraftValidationIssue.invalidRecipient =>
      l10n.agentEmailDraftValidationInvalidRecipient,
    AgentEmailDraftValidationIssue.tooManyRecipients =>
      l10n.agentEmailDraftValidationTooManyRecipients,
    AgentEmailDraftValidationIssue.missingSubject =>
      l10n.agentEmailDraftValidationMissingSubject,
    AgentEmailDraftValidationIssue.invalidSubject =>
      l10n.agentEmailDraftValidationInvalidSubject,
    AgentEmailDraftValidationIssue.missingBody =>
      l10n.agentEmailDraftValidationMissingBody,
    AgentEmailDraftValidationIssue.invalidBody =>
      l10n.agentEmailDraftValidationInvalidBody,
    AgentEmailDraftValidationIssue.invalidReplyThread =>
      l10n.agentEmailDraftValidationInvalidReplyThread,
    AgentEmailDraftValidationIssue.invalidSourceReference =>
      l10n.agentCalendarEventDraftValidationInvalidSourceReference,
    AgentEmailDraftValidationIssue.invalidAttachmentMetadata =>
      l10n.agentEmailDraftValidationInvalidAttachment,
    AgentEmailDraftValidationIssue.tooManyAttachments =>
      l10n.agentEmailDraftValidationTooManyAttachments,
    AgentEmailDraftValidationIssue.invalidProviderAccountAlias =>
      l10n.agentEmailDraftValidationInvalidAccountAlias,
  };
}

String? _emptyToNull(String value) {
  final trimmed = value.trim();
  return trimmed.isEmpty ? null : trimmed;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb < 10 ? 1 : 0)} KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
  final gb = mb / 1024;
  return '${gb.toStringAsFixed(gb < 10 ? 1 : 0)} GB';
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
