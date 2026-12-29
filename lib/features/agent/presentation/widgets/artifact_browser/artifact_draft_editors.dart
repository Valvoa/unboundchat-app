// SPDX-License-Identifier: MIT
part of '../agent_artifact_browser_sheet.dart';

class _EmailDraftEditorSheet extends ConsumerStatefulWidget {
  const _EmailDraftEditorSheet({
    required this.runId,
    required this.entry,
    required this.initialDraft,
  });

  final int runId;
  final AgentArtifactEntry entry;
  final AgentArtifactDraft<AgentEmailDraft>? initialDraft;

  @override
  ConsumerState<_EmailDraftEditorSheet> createState() =>
      _EmailDraftEditorSheetState();
}

class _EmailDraftEditorSheetState
    extends ConsumerState<_EmailDraftEditorSheet> {
  late final TextEditingController _toController;
  late final TextEditingController _ccController;
  late final TextEditingController _bccController;
  late final TextEditingController _subjectController;
  late final TextEditingController _bodyController;
  late final TextEditingController _accountAliasController;
  late final TextEditingController _replyThreadController;
  late AgentEmailDraftStatus _status;
  AgentEmailDraftValidation _validation = const AgentEmailDraftValidation([]);
  bool _saving = false;
  late String _savedPayload;
  int? _expectedRevision;
  late final Future<int> _capturedRevision;

  AgentEmailDraft? get _initial => widget.initialDraft?.draft;

  @override
  void initState() {
    super.initState();
    _expectedRevision = widget.initialDraft?.revision;
    _capturedRevision = _expectedRevision != null
        ? Future.value(_expectedRevision!)
        : _captureUnreadableDraftRevision(
            ref.read(agentArtifactsControllerProvider),
            widget.runId,
            widget.entry.id,
          );
    final draft = _initial ?? const AgentEmailDraft();
    _toController = TextEditingController(
      text: AgentEmailDraft.recipientText(draft.to),
    );
    _ccController = TextEditingController(
      text: AgentEmailDraft.recipientText(draft.cc),
    );
    _bccController = TextEditingController(
      text: AgentEmailDraft.recipientText(draft.bcc),
    );
    _subjectController = TextEditingController(text: draft.subject);
    _bodyController = TextEditingController(text: draft.body);
    _accountAliasController = TextEditingController(
      text: draft.providerAccountAlias ?? '',
    );
    _replyThreadController = TextEditingController(
      text: draft.replyThreadId ?? '',
    );
    _status = draft.status;
    _savedPayload = _currentDraft().toJsonString();
  }

  @override
  void dispose() {
    _toController.dispose();
    _ccController.dispose();
    _bccController.dispose();
    _subjectController.dispose();
    _bodyController.dispose();
    _accountAliasController.dispose();
    _replyThreadController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final draft = _initial ?? const AgentEmailDraft();
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentEmailDraftEditorSheet),
      container: true,
      label: l10n.agentEmailDraftEditorTitle,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.86,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _EmailDraftEditorHeader(
              entry: widget.entry,
              onExport: _export,
              onClose: () => Navigator.pop(context),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            if (_initial == null)
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: _EmailDraftLoadFailed(fileName: widget.entry.fileName),
              ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.all(AppSpacing.l),
                children: [
                  const _EmailDraftBoundaryNote(),
                  if (_validation.issues.isNotEmpty) ...[
                    const SizedBox(height: AppSpacing.m),
                    _EmailDraftValidationSummary(validation: _validation),
                  ],
                  const SizedBox(height: AppSpacing.l),
                  _recipientField(
                    key: const ValueKey(ScenarioKeys.agentEmailDraftToField),
                    contactButtonKey: const ValueKey(
                      ScenarioKeys.agentEmailDraftToContactButton,
                    ),
                    controller: _toController,
                    label: l10n.agentEmailDraftToLabel,
                    semanticLabel: l10n.agentEmailDraftToLabel,
                    requiredForReady: true,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _recipientField(
                    key: const ValueKey(ScenarioKeys.agentEmailDraftCcField),
                    contactButtonKey: const ValueKey(
                      ScenarioKeys.agentEmailDraftCcContactButton,
                    ),
                    controller: _ccController,
                    label: l10n.agentEmailDraftCcLabel,
                    semanticLabel: l10n.agentEmailDraftCcLabel,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _recipientField(
                    key: const ValueKey(ScenarioKeys.agentEmailDraftBccField),
                    contactButtonKey: const ValueKey(
                      ScenarioKeys.agentEmailDraftBccContactButton,
                    ),
                    controller: _bccController,
                    label: l10n.agentEmailDraftBccLabel,
                    semanticLabel: l10n.agentEmailDraftBccLabel,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentEmailDraftSubjectField,
                    ),
                    controller: _subjectController,
                    label: l10n.agentEmailDraftSubjectLabel,
                    semanticLabel: l10n.agentEmailDraftSubjectLabel,
                    errorText: _subjectError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(ScenarioKeys.agentEmailDraftBodyField),
                    controller: _bodyController,
                    label: l10n.agentEmailDraftBodyLabel,
                    semanticLabel: l10n.agentEmailDraftBodyLabel,
                    errorText: _bodyError(l10n),
                    minLines: 8,
                    maxLines: 16,
                    textInputAction: TextInputAction.newline,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentEmailDraftAccountAliasField,
                    ),
                    controller: _accountAliasController,
                    label: l10n.agentEmailDraftAccountAliasLabel,
                    semanticLabel: l10n.agentEmailDraftAccountAliasLabel,
                    errorText: _aliasError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentEmailDraftReplyThreadField,
                    ),
                    controller: _replyThreadController,
                    label: l10n.agentEmailDraftReplyThreadLabel,
                    semanticLabel: l10n.agentEmailDraftReplyThreadLabel,
                    errorText: _replyThreadError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _statusDropdown(l10n),
                  const SizedBox(height: AppSpacing.l),
                  _AttachmentList(attachments: draft.attachments),
                  const SizedBox(height: AppSpacing.l),
                ],
              ),
            ),
            ...[
              Divider(height: 1, color: context.chroma.borderSubtle),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.agentEmailDraftLocalFooter,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          color: context.chroma.textTertiary,
                          height: 1.3,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.m),
                    Semantics(
                      button: true,
                      label: l10n.agentEmailDraftSave,
                      child: FilledButton.icon(
                        key: const ValueKey(
                          ScenarioKeys.agentEmailDraftSaveButton,
                        ),
                        onPressed: _saving ? null : _save,
                        icon: _saving
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: context.chroma.textPrimary,
                                ),
                              )
                            : const Icon(AppIcons.saveOutlined, size: 16),
                        label: Text(l10n.agentEmailDraftSave),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _recipientField({
    required Key key,
    required Key contactButtonKey,
    required TextEditingController controller,
    required String label,
    required String semanticLabel,
    bool requiredForReady = false,
  }) {
    final l10n = AppLocalizations.of(context)!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: _textField(
            key: key,
            controller: controller,
            label: requiredForReady && _status == AgentEmailDraftStatus.ready
                ? '$label *'
                : label,
            semanticLabel: semanticLabel,
            errorText: _recipientError(l10n),
            textInputAction: TextInputAction.next,
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        _ContactPickerButton(
          key: contactButtonKey,
          tooltip: '${l10n.search} ${l10n.googleConnectorProductContacts}',
          onPressed: () => _pickContact(controller),
        ),
      ],
    );
  }

  Future<void> _pickContact(TextEditingController controller) async {
    final l10n = AppLocalizations.of(context)!;
    try {
      final email = await _ContactRecipientPickerSheet.show(context: context);
      if (!mounted || email == null) return;
      _appendRecipient(controller, email);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentDraftContactPickerDegraded,
        fields: {'draftType': LogValue.token('email')},
        error: error,
        localErrorDetail: true,
      );
      if (!mounted) return;
      AppFeedback.error(context, l10n.couldNotLoadThisSection);
    }
  }

  void _appendRecipient(TextEditingController controller, String email) {
    final current = AgentEmailDraft.parseRecipientText(
      controller.text,
    ).toList();
    final seen = current.map((value) => value.toLowerCase()).toSet();
    if (!seen.contains(email.toLowerCase())) {
      current.add(email);
    }
    controller.text = AgentEmailDraft.recipientText(current);
    controller.selection = TextSelection.collapsed(
      offset: controller.text.length,
    );
    _revalidateIfNeeded();
  }

  Widget _textField({
    required Key key,
    required TextEditingController controller,
    required String label,
    required String semanticLabel,
    String? errorText,
    int minLines = 1,
    int maxLines = 1,
    TextInputAction? textInputAction,
  }) {
    return Semantics(
      textField: true,
      label: semanticLabel,
      child: TextField(
        key: key,
        controller: controller,
        minLines: minLines,
        maxLines: maxLines,
        textInputAction: textInputAction,
        onChanged: (_) => _revalidateIfNeeded(),
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 13,
          color: context.chroma.textPrimary,
          height: 1.35,
        ),
        decoration: InputDecoration(
          labelText: label,
          errorText: errorText,
          filled: true,
          fillColor: context.chroma.chrome,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.s),
          ),
        ),
      ),
    );
  }

  Widget _statusDropdown(AppLocalizations l10n) {
    return Semantics(
      label: l10n.agentEmailDraftStatusLabel,
      child: DropdownButtonFormField<AgentEmailDraftStatus>(
        key: const ValueKey(ScenarioKeys.agentEmailDraftStatusDropdown),
        initialValue: _status,
        decoration: InputDecoration(
          labelText: l10n.agentEmailDraftStatusLabel,
          filled: true,
          fillColor: context.chroma.chrome,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.s),
          ),
        ),
        items: _emailDraftStatusOptions(_status)
            .map(
              (status) => DropdownMenuItem(
                value: status,
                child: Text(_emailDraftStatusLabel(l10n, status)),
              ),
            )
            .toList(growable: false),
        onChanged: (status) {
          if (status == null) return;
          setState(() {
            _status = status;
            _validation = _currentDraft().validate();
          });
        },
      ),
    );
  }

  String? _recipientError(AppLocalizations l10n) {
    if (_validation.has(AgentEmailDraftValidationIssue.invalidRecipient)) {
      return l10n.agentEmailDraftValidationInvalidRecipient;
    }
    if (_validation.has(AgentEmailDraftValidationIssue.tooManyRecipients)) {
      return l10n.agentEmailDraftValidationTooManyRecipients;
    }
    if (_validation.has(AgentEmailDraftValidationIssue.missingRecipient)) {
      return l10n.agentEmailDraftValidationMissingRecipient;
    }
    return null;
  }

  String? _subjectError(AppLocalizations l10n) {
    if (_validation.has(AgentEmailDraftValidationIssue.invalidSubject)) {
      return l10n.agentEmailDraftValidationInvalidSubject;
    }
    if (_validation.has(AgentEmailDraftValidationIssue.missingSubject)) {
      return l10n.agentEmailDraftValidationMissingSubject;
    }
    return null;
  }

  String? _bodyError(AppLocalizations l10n) {
    if (_validation.has(AgentEmailDraftValidationIssue.invalidBody)) {
      return l10n.agentEmailDraftValidationInvalidBody;
    }
    if (_validation.has(AgentEmailDraftValidationIssue.missingBody)) {
      return l10n.agentEmailDraftValidationMissingBody;
    }
    return null;
  }

  String? _replyThreadError(AppLocalizations l10n) {
    if (_validation.has(AgentEmailDraftValidationIssue.invalidReplyThread)) {
      return l10n.agentEmailDraftValidationInvalidReplyThread;
    }
    return null;
  }

  String? _aliasError(AppLocalizations l10n) {
    if (_validation.has(
      AgentEmailDraftValidationIssue.invalidProviderAccountAlias,
    )) {
      return l10n.agentEmailDraftValidationInvalidAccountAlias;
    }
    return null;
  }

  void _revalidateIfNeeded() {
    if (_validation.issues.isEmpty) return;
    setState(() {
      _validation = _currentDraft().validate();
    });
  }

  AgentEmailDraft _currentDraft() {
    return AgentEmailDraft(
      to: AgentEmailDraft.parseRecipientText(_toController.text),
      cc: AgentEmailDraft.parseRecipientText(_ccController.text),
      bcc: AgentEmailDraft.parseRecipientText(_bccController.text),
      subject: _subjectController.text,
      body: _bodyController.text,
      providerAccountAlias: _emptyToNull(_accountAliasController.text),
      replyThreadId: _emptyToNull(_replyThreadController.text),
      sourceEventId: _initial?.sourceEventId,
      sourceThreadId: _initial?.sourceThreadId,
      attachments: _initial?.attachments ?? const [],
      status: _status,
    );
  }

  Future<bool> _save() async {
    if (_saving) return false;
    final l10n = AppLocalizations.of(context)!;
    final draft = _currentDraft();
    final validation = draft.validate();
    setState(() {
      _validation = validation;
    });
    if (!validation.isValid) {
      AppFeedback.warning(context, l10n.agentEmailDraftInvalid);
      return false;
    }

    setState(() => _saving = true);
    final stopwatch = Stopwatch()..start();
    final fields = {
      'draftType': LogValue.token('email'),
      'run': LogValue.ref(LogRef.rowId(widget.runId)),
      'file': LogValue.ref(LogRef.rowId(widget.entry.id)),
    };
    AppLogger.instance.event(
      LogEvents.agentArtifactDraftSaveStarted,
      fields: fields,
    );
    try {
      _expectedRevision ??= await _capturedRevision;
      final pending = ref
          .read(agentArtifactsControllerProvider)
          .saveEmailDraft(
            runId: widget.runId,
            fileId: widget.entry.id,
            draft: draft.normalizedForSave(),
            expectedRevision: _expectedRevision!,
          );
      final result = await _settleDraftSave(pending, fields);
      AppLogger.instance.event(
        result.saved
            ? LogEvents.agentArtifactDraftSaveOk
            : LogEvents.agentArtifactDraftSaveFailed,
        fields: {
          ...fields,
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'state': LogValue.token(result.status.name),
          if (!result.saved)
            'errorCode': LogValue.errorCode(
              AppErrorCode.boundedOperationFailed,
            ),
        },
      );
      if (result.saved) {
        _savedPayload = draft.toJsonString();
        _expectedRevision = _expectedRevision! + 1;
      }
      if (!mounted) return result.saved;
      if (result.saved) {
        AppFeedback.success(context, l10n.agentEmailDraftSaved);
      } else {
        final nextValidation = result.validation;
        if (nextValidation != null) {
          setState(() => _validation = nextValidation);
        }
        AppFeedback.error(context, l10n.agentEmailDraftSaveFailed);
      }
      return result.saved;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactDraftSaveFailed,
        fields: {
          ...fields,
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.boundedOperationFailed),
        },
        error: error,
      );
      if (!mounted) return false;
      AppFeedback.error(context, l10n.agentEmailDraftSaveFailed);
      return false;
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _export() async {
    if (_saving) return;
    if (_currentDraft().toJsonString() != _savedPayload) {
      final saved = await _save();
      if (!mounted || !saved) return;
      // Editing can continue during storage. Export only the payload whose
      // save actually settled, never a newer visible edit.
      if (_currentDraft().toJsonString() != _savedPayload) {
        AppLogger.instance.event(
          LogEvents.agentArtifactExportDegraded,
          fields: {
            'draftType': LogValue.token('email'),
            'state': LogValue.token('draft_changed_during_save'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.asyncOperationCancelled,
            ),
          },
        );
        return;
      }
    }
    final l10n = AppLocalizations.of(context)!;
    try {
      await _confirmAndExportArtifact(
        context: context,
        ref: ref,
        runId: widget.runId,
        entry: widget.entry,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactExportDegraded,
        fields: {'draftType': LogValue.token('email')},
        error: error,
        localErrorDetail: true,
      );
      if (!mounted) return;
      AppFeedback.error(context, l10n.agentArtifactsExportFailed);
    }
  }
}

class _CalendarEventDraftEditorSheet extends ConsumerStatefulWidget {
  const _CalendarEventDraftEditorSheet({
    required this.runId,
    required this.entry,
    required this.initialDraft,
  });

  final int runId;
  final AgentArtifactEntry entry;
  final AgentArtifactDraft<AgentCalendarEventDraft>? initialDraft;

  @override
  ConsumerState<_CalendarEventDraftEditorSheet> createState() =>
      _CalendarEventDraftEditorSheetState();
}

class _CalendarEventDraftEditorSheetState
    extends ConsumerState<_CalendarEventDraftEditorSheet> {
  late final TextEditingController _titleController;
  late final TextEditingController _startController;
  late final TextEditingController _endController;
  late final TextEditingController _timeZoneController;
  late final TextEditingController _locationController;
  late final TextEditingController _conferencingNoteController;
  late final TextEditingController _attendeesController;
  late final TextEditingController _descriptionController;
  late final TextEditingController _calendarTargetController;
  late final TextEditingController _sourceThreadController;
  late final TextEditingController _sourceEventController;
  late AgentCalendarEventDraftStatus _status;
  AgentCalendarEventDraftValidation _validation =
      const AgentCalendarEventDraftValidation([]);
  bool _saving = false;
  late String _savedPayload;
  int? _expectedRevision;
  late final Future<int> _capturedRevision;

  AgentCalendarEventDraft? get _initial => widget.initialDraft?.draft;

  @override
  void initState() {
    super.initState();
    _expectedRevision = widget.initialDraft?.revision;
    _capturedRevision = _expectedRevision != null
        ? Future.value(_expectedRevision!)
        : _captureUnreadableDraftRevision(
            ref.read(agentArtifactsControllerProvider),
            widget.runId,
            widget.entry.id,
            calendar: true,
          );
    final draft = _initial ?? const AgentCalendarEventDraft();
    _titleController = TextEditingController(text: draft.title);
    _startController = TextEditingController(text: draft.startTime);
    _endController = TextEditingController(text: draft.endTime);
    _timeZoneController = TextEditingController(text: draft.timeZone);
    _locationController = TextEditingController(text: draft.location);
    _conferencingNoteController = TextEditingController(
      text: draft.conferencingNote,
    );
    _attendeesController = TextEditingController(
      text: AgentCalendarEventDraft.attendeeText(draft.attendees),
    );
    _descriptionController = TextEditingController(text: draft.description);
    _calendarTargetController = TextEditingController(
      text: draft.calendarTargetAlias ?? '',
    );
    _sourceThreadController = TextEditingController(
      text: draft.sourceThreadId ?? '',
    );
    _sourceEventController = TextEditingController(
      text: draft.sourceEventId ?? '',
    );
    _status = draft.status;
    _savedPayload = _currentDraft().toJsonString();
  }

  @override
  void dispose() {
    _titleController.dispose();
    _startController.dispose();
    _endController.dispose();
    _timeZoneController.dispose();
    _locationController.dispose();
    _conferencingNoteController.dispose();
    _attendeesController.dispose();
    _descriptionController.dispose();
    _calendarTargetController.dispose();
    _sourceThreadController.dispose();
    _sourceEventController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentCalendarEventDraftEditorSheet),
      container: true,
      label: l10n.agentCalendarEventDraftEditorTitle,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _CalendarEventDraftEditorHeader(
              entry: widget.entry,
              onExport: _export,
              onClose: () => Navigator.pop(context),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            if (_initial == null)
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: _CalendarEventDraftLoadFailed(
                  fileName: widget.entry.fileName,
                ),
              ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.all(AppSpacing.l),
                children: [
                  const _CalendarEventDraftBoundaryNote(),
                  if (_validation.issues.isNotEmpty) ...[
                    const SizedBox(height: AppSpacing.m),
                    _CalendarEventDraftValidationSummary(
                      validation: _validation,
                    ),
                  ],
                  const SizedBox(height: AppSpacing.l),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftTitleField,
                    ),
                    controller: _titleController,
                    label: _readyLabel(l10n.agentCalendarEventDraftTitleLabel),
                    semanticLabel: l10n.agentCalendarEventDraftTitleLabel,
                    errorText: _titleError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftStartField,
                    ),
                    controller: _startController,
                    label: _readyLabel(l10n.agentCalendarEventDraftStartLabel),
                    semanticLabel: l10n.agentCalendarEventDraftStartLabel,
                    errorText: _startError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftEndField,
                    ),
                    controller: _endController,
                    label: _readyLabel(l10n.agentCalendarEventDraftEndLabel),
                    semanticLabel: l10n.agentCalendarEventDraftEndLabel,
                    errorText: _endError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftTimeZoneField,
                    ),
                    controller: _timeZoneController,
                    label: l10n.agentCalendarEventDraftTimeZoneLabel,
                    semanticLabel: l10n.agentCalendarEventDraftTimeZoneLabel,
                    errorText: _timeZoneError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftLocationField,
                    ),
                    controller: _locationController,
                    label: l10n.agentCalendarEventDraftLocationLabel,
                    semanticLabel: l10n.agentCalendarEventDraftLocationLabel,
                    errorText: _locationError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftConferencingNoteField,
                    ),
                    controller: _conferencingNoteController,
                    label: l10n.agentCalendarEventDraftConferencingNoteLabel,
                    semanticLabel:
                        l10n.agentCalendarEventDraftConferencingNoteLabel,
                    errorText: _conferencingNoteError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _attendeesField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftAttendeesField,
                    ),
                    contactButtonKey: const ValueKey(
                      ScenarioKeys
                          .agentCalendarEventDraftAttendeesContactButton,
                    ),
                    controller: _attendeesController,
                    label: l10n.agentCalendarEventDraftAttendeesLabel,
                    semanticLabel: l10n.agentCalendarEventDraftAttendeesLabel,
                    errorText: _attendeesError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftDescriptionField,
                    ),
                    controller: _descriptionController,
                    label: l10n.agentCalendarEventDraftDescriptionLabel,
                    semanticLabel: l10n.agentCalendarEventDraftDescriptionLabel,
                    errorText: _descriptionError(l10n),
                    minLines: 5,
                    maxLines: 12,
                    textInputAction: TextInputAction.newline,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftCalendarTargetField,
                    ),
                    controller: _calendarTargetController,
                    label: l10n.agentCalendarEventDraftCalendarTargetLabel,
                    semanticLabel:
                        l10n.agentCalendarEventDraftCalendarTargetLabel,
                    errorText: _calendarTargetError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftSourceThreadField,
                    ),
                    controller: _sourceThreadController,
                    label: l10n.agentCalendarEventDraftSourceThreadLabel,
                    semanticLabel:
                        l10n.agentCalendarEventDraftSourceThreadLabel,
                    errorText: _sourceReferenceError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _textField(
                    key: const ValueKey(
                      ScenarioKeys.agentCalendarEventDraftSourceEventField,
                    ),
                    controller: _sourceEventController,
                    label: l10n.agentCalendarEventDraftSourceEventLabel,
                    semanticLabel: l10n.agentCalendarEventDraftSourceEventLabel,
                    errorText: _sourceReferenceError(l10n),
                    textInputAction: TextInputAction.next,
                  ),
                  const SizedBox(height: AppSpacing.m),
                  _statusDropdown(l10n),
                  const SizedBox(height: AppSpacing.l),
                ],
              ),
            ),
            ...[
              Divider(height: 1, color: context.chroma.borderSubtle),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        l10n.agentCalendarEventDraftLocalFooter,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: AppTypography.fontFamily,
                          fontSize: 12,
                          color: context.chroma.textTertiary,
                          height: 1.3,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.m),
                    Semantics(
                      button: true,
                      label: l10n.agentCalendarEventDraftSave,
                      child: FilledButton.icon(
                        key: const ValueKey(
                          ScenarioKeys.agentCalendarEventDraftSaveButton,
                        ),
                        onPressed: _saving ? null : _save,
                        icon: _saving
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: context.chroma.textPrimary,
                                ),
                              )
                            : const Icon(AppIcons.saveOutlined, size: 16),
                        label: Text(l10n.agentCalendarEventDraftSave),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _readyLabel(String label) {
    return _status == AgentCalendarEventDraftStatus.ready ? '$label *' : label;
  }

  Widget _attendeesField({
    required Key key,
    required Key contactButtonKey,
    required TextEditingController controller,
    required String label,
    required String semanticLabel,
    String? errorText,
    TextInputAction? textInputAction,
  }) {
    final l10n = AppLocalizations.of(context)!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: _textField(
            key: key,
            controller: controller,
            label: label,
            semanticLabel: semanticLabel,
            errorText: errorText,
            textInputAction: textInputAction,
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        _ContactPickerButton(
          key: contactButtonKey,
          tooltip: '${l10n.search} ${l10n.googleConnectorProductContacts}',
          onPressed: () => _pickContact(controller),
        ),
      ],
    );
  }

  Future<void> _pickContact(TextEditingController controller) async {
    final l10n = AppLocalizations.of(context)!;
    try {
      final email = await _ContactRecipientPickerSheet.show(context: context);
      if (!mounted || email == null) return;
      _appendAttendee(controller, email);
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentDraftContactPickerDegraded,
        fields: {'draftType': LogValue.token('calendar')},
        error: error,
        localErrorDetail: true,
      );
      if (!mounted) return;
      AppFeedback.error(context, l10n.couldNotLoadThisSection);
    }
  }

  void _appendAttendee(TextEditingController controller, String email) {
    final current = AgentCalendarEventDraft.parseAttendeeText(
      controller.text,
    ).toList();
    final seen = current.map((value) => value.toLowerCase()).toSet();
    if (!seen.contains(email.toLowerCase())) {
      current.add(email);
    }
    controller.text = AgentCalendarEventDraft.attendeeText(current);
    controller.selection = TextSelection.collapsed(
      offset: controller.text.length,
    );
    _revalidateIfNeeded();
  }

  Widget _textField({
    required Key key,
    required TextEditingController controller,
    required String label,
    required String semanticLabel,
    String? errorText,
    int minLines = 1,
    int maxLines = 1,
    TextInputAction? textInputAction,
  }) {
    return Semantics(
      textField: true,
      label: semanticLabel,
      child: TextField(
        key: key,
        controller: controller,
        minLines: minLines,
        maxLines: maxLines,
        textInputAction: textInputAction,
        onChanged: (_) => _revalidateIfNeeded(),
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 13,
          color: context.chroma.textPrimary,
          height: 1.35,
        ),
        decoration: InputDecoration(
          labelText: label,
          errorText: errorText,
          filled: true,
          fillColor: context.chroma.chrome,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.s),
          ),
        ),
      ),
    );
  }

  Widget _statusDropdown(AppLocalizations l10n) {
    return Semantics(
      label: l10n.agentCalendarEventDraftStatusLabel,
      child: DropdownButtonFormField<AgentCalendarEventDraftStatus>(
        key: const ValueKey(ScenarioKeys.agentCalendarEventDraftStatusDropdown),
        initialValue: _status,
        decoration: InputDecoration(
          labelText: l10n.agentCalendarEventDraftStatusLabel,
          filled: true,
          fillColor: context.chroma.chrome,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(AppRadius.s),
          ),
        ),
        items: _calendarEventDraftStatusOptions(_status)
            .map(
              (status) => DropdownMenuItem(
                value: status,
                child: Text(_calendarEventDraftStatusLabel(l10n, status)),
              ),
            )
            .toList(growable: false),
        onChanged: (status) {
          if (status == null) return;
          setState(() {
            _status = status;
            _validation = _currentDraft().validate();
          });
        },
      ),
    );
  }

  String? _titleError(AppLocalizations l10n) {
    if (_validation.has(AgentCalendarEventDraftValidationIssue.invalidTitle)) {
      return l10n.agentCalendarEventDraftValidationInvalidTitle;
    }
    if (_validation.has(AgentCalendarEventDraftValidationIssue.missingTitle)) {
      return l10n.agentCalendarEventDraftValidationMissingTitle;
    }
    return null;
  }

  String? _startError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidStartTime,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidStart;
    }
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.missingStartTime,
    )) {
      return l10n.agentCalendarEventDraftValidationMissingStart;
    }
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidDateRange,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidDateRange;
    }
    return null;
  }

  String? _endError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidEndTime,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidEnd;
    }
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.missingEndTime,
    )) {
      return l10n.agentCalendarEventDraftValidationMissingEnd;
    }
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidDateRange,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidDateRange;
    }
    return null;
  }

  String? _timeZoneError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidTimeZone,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidTimeZone;
    }
    return null;
  }

  String? _attendeesError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidAttendee,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidAttendee;
    }
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.tooManyAttendees,
    )) {
      return l10n.agentCalendarEventDraftValidationTooManyAttendees;
    }
    return null;
  }

  String? _locationError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidLocation,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidText;
    }
    return null;
  }

  String? _conferencingNoteError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidConferencingNote,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidText;
    }
    return null;
  }

  String? _descriptionError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidDescription,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidText;
    }
    return null;
  }

  String? _calendarTargetError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidCalendarTarget,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidCalendarTarget;
    }
    return null;
  }

  String? _sourceReferenceError(AppLocalizations l10n) {
    if (_validation.has(
      AgentCalendarEventDraftValidationIssue.invalidSourceReference,
    )) {
      return l10n.agentCalendarEventDraftValidationInvalidSourceReference;
    }
    return null;
  }

  void _revalidateIfNeeded() {
    if (_validation.issues.isEmpty) return;
    setState(() {
      _validation = _currentDraft().validate();
    });
  }

  AgentCalendarEventDraft _currentDraft() {
    return AgentCalendarEventDraft(
      title: _titleController.text,
      startTime: _startController.text,
      endTime: _endController.text,
      timeZone: _timeZoneController.text,
      location: _locationController.text,
      conferencingNote: _conferencingNoteController.text,
      attendees: AgentCalendarEventDraft.parseAttendeeText(
        _attendeesController.text,
      ),
      description: _descriptionController.text,
      calendarTargetAlias: _emptyToNull(_calendarTargetController.text),
      sourceThreadId: _emptyToNull(_sourceThreadController.text),
      sourceEventId: _emptyToNull(_sourceEventController.text),
      status: _status,
    );
  }

  Future<bool> _save() async {
    if (_saving) return false;
    final l10n = AppLocalizations.of(context)!;
    final draft = _currentDraft();
    final validation = draft.validate();
    setState(() {
      _validation = validation;
    });
    if (!validation.isValid) {
      AppFeedback.warning(context, l10n.agentCalendarEventDraftInvalid);
      return false;
    }

    setState(() => _saving = true);
    final stopwatch = Stopwatch()..start();
    final fields = {
      'draftType': LogValue.token('calendar'),
      'run': LogValue.ref(LogRef.rowId(widget.runId)),
      'file': LogValue.ref(LogRef.rowId(widget.entry.id)),
    };
    AppLogger.instance.event(
      LogEvents.agentArtifactDraftSaveStarted,
      fields: fields,
    );
    try {
      _expectedRevision ??= await _capturedRevision;
      final pending = ref
          .read(agentArtifactsControllerProvider)
          .saveCalendarEventDraft(
            runId: widget.runId,
            fileId: widget.entry.id,
            draft: draft.normalizedForSave(),
            expectedRevision: _expectedRevision!,
          );
      final result = await _settleDraftSave(pending, fields);
      AppLogger.instance.event(
        result.saved
            ? LogEvents.agentArtifactDraftSaveOk
            : LogEvents.agentArtifactDraftSaveFailed,
        fields: {
          ...fields,
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'state': LogValue.token(result.status.name),
          if (!result.saved)
            'errorCode': LogValue.errorCode(
              AppErrorCode.boundedOperationFailed,
            ),
        },
      );
      if (result.saved) {
        _savedPayload = draft.toJsonString();
        _expectedRevision = _expectedRevision! + 1;
      }
      if (!mounted) return result.saved;
      if (result.saved) {
        AppFeedback.success(context, l10n.agentCalendarEventDraftSaved);
      } else {
        final nextValidation = result.validation;
        if (nextValidation != null) {
          setState(() => _validation = nextValidation);
        }
        AppFeedback.error(context, l10n.agentCalendarEventDraftSaveFailed);
      }
      return result.saved;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactDraftSaveFailed,
        fields: {
          ...fields,
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.boundedOperationFailed),
        },
        error: error,
      );
      if (!mounted) return false;
      AppFeedback.error(context, l10n.agentCalendarEventDraftSaveFailed);
      return false;
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Future<void> _export() async {
    if (_saving) return;
    if (_currentDraft().toJsonString() != _savedPayload) {
      final saved = await _save();
      if (!mounted || !saved) return;
      // Editing can continue during storage. Export only the payload whose
      // save actually settled, never a newer visible edit.
      if (_currentDraft().toJsonString() != _savedPayload) {
        AppLogger.instance.event(
          LogEvents.agentArtifactExportDegraded,
          fields: {
            'draftType': LogValue.token('calendar'),
            'state': LogValue.token('draft_changed_during_save'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.asyncOperationCancelled,
            ),
          },
        );
        return;
      }
    }
    final l10n = AppLocalizations.of(context)!;
    try {
      await _confirmAndExportArtifact(
        context: context,
        ref: ref,
        runId: widget.runId,
        entry: widget.entry,
      );
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.agentArtifactExportDegraded,
        fields: {'draftType': LogValue.token('calendar')},
        error: error,
        localErrorDetail: true,
      );
      if (!mounted) return;
      AppFeedback.error(context, l10n.agentArtifactsExportFailed);
    }
  }
}

// The deadline reports UNKNOWN while the original write retains ownership.
// Await its settlement even when the editor has been disposed.
Future<T> _settleDraftSave<T>(
  Future<T> pending,
  Map<String, LogValue> fields,
) async {
  try {
    return await bounded(
      pending,
      within: InteractionBudgets.storage,
      onTimeout: LogEvents.agentArtifactDraftSaveTimedOut,
      fields: fields,
    );
    // log-hygiene: ignore bounded owns the timeout diagnostic; the editor owns settlement.
  } on TimeoutException {
    return await pending;
  }
}

// Capture when the form opens, before the user supplies replacement content.
// Failed reads stay fail-closed; the save path reports the refusal to the user.
Future<int> _captureUnreadableDraftRevision(
  AgentArtifactActions actions,
  int runId,
  int fileId, {
  bool calendar = false,
}) async {
  try {
    final file = await actions.artifactFile(runId: runId, fileId: fileId);
    if (file == null) return -1;
    // A writer may repair the row between the failed parse and this read.
    // Never use that writer's revision to overwrite content this form did not show.
    final nowReadable = calendar
        ? await actions.calendarEventDraft(runId: runId, fileId: fileId) != null
        : await actions.emailDraft(runId: runId, fileId: fileId) != null;
    return nowReadable ? -1 : file.localRevision;
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.agentArtifactDraftSaveFailed,
      error: error,
      stackTrace: stackTrace,
      fields: {
        'run': LogValue.ref(LogRef.rowId(runId)),
        'file': LogValue.ref(LogRef.rowId(fileId)),
        'state': LogValue.token('revision_unavailable'),
      },
    );
    return -1;
  }
}
