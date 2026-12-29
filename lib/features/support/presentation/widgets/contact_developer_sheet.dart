// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/constants/api_constants.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/paywall_copy.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/supabase_providers.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../chat/domain/message_content_text.dart';
import '../../../chat/domain/ui_blocks/ui_blocks_plain_text.dart';
import '../../data/repositories/developer_contact_repository.dart';
import '../../domain/developer_contact.dart';

Future<void> showContactDeveloperSheet({
  required BuildContext context,
  Message? message,
  String? contentOverride,
  ContactReason? initialReason,
  bool initialAttachDiagnostics = false,
  String? initialEmail,
}) {
  if (ApiConstants.supportEndpoint.isEmpty) {
    AppFeedback.info(context, AppLocalizations.of(context)!.notConfigured);
    return Future<void>.value();
  }
  return showAppSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (_) => ContactDeveloperSheet(
      message: message,
      contentOverride: contentOverride,
      initialReason: initialReason,
      initialAttachDiagnostics: initialAttachDiagnostics,
      initialEmail: initialEmail,
    ),
  );
}

class ContactDeveloperSheet extends ConsumerStatefulWidget {
  const ContactDeveloperSheet({
    super.key,
    this.message,
    this.contentOverride,
    this.initialReason,
    this.initialAttachDiagnostics = false,
    this.initialEmail,
  });

  final Message? message;
  final String? contentOverride;
  final ContactReason? initialReason;

  /// Presets only the metadata-only diagnostics. The log text always starts
  /// off and is attached only when the person turns it on in the sheet.
  final bool initialAttachDiagnostics;
  final String? initialEmail;

  @override
  ConsumerState<ContactDeveloperSheet> createState() =>
      _ContactDeveloperSheetState();
}

class _ContactDeveloperSheetState extends ConsumerState<ContactDeveloperSheet> {
  final _emailKey = GlobalKey<FormFieldState<String>>();
  final _emailController = TextEditingController();
  final _emailFocusNode = FocusNode();
  final TextEditingController _detailsController = TextEditingController();
  late ContactReason _reason = widget.initialReason ?? ContactReason.bug;
  late bool _attachDiagnostics = widget.initialAttachDiagnostics;
  bool _attachLogText = false;
  bool _submitting = false;
  bool _outcomeUnknown = false;
  bool _sent = false;

  @override
  void initState() {
    super.initState();
    // Reading the account should not create the sync service just to prefill
    // an optional email; this provider also handles uninitialized Supabase.
    _emailController.text =
        widget.initialEmail ?? ref.read(currentUserProvider)?.email ?? '';
  }

  @override
  void dispose() {
    _emailController.dispose();
    _emailFocusNode.dispose();
    _detailsController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (!(_emailKey.currentState?.validate() ?? false)) {
      _emailFocusNode.requestFocus();
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final navigator = Navigator.of(context);
    final sheetRoute = ModalRoute.of(context);
    final content = _reportContent;
    final imageUrl = content == null
        ? null
        : extractImageUrl(
            widget.contentOverride ?? widget.message?.content ?? '',
          );
    final cleanContent = _cleanReportContent(content);

    setState(() => _submitting = true);
    final submission = ref
        .read(developerContactRepositoryProvider)
        .submit(
          replyEmail: _emailController.text,
          reason: _reason,
          source: widget.message == null
              ? ContactSource.settings
              : ContactSource.messageActions,
          includeDiagnostics: _attachDiagnostics,
          includeLogs: _attachLogText,
          userNote: _detailsController.text,
          message: widget.message,
          // A passed text (even '') is the only reportable text; without this
          // the repository would fall back to the raw message content.
          content: widget.contentOverride != null
              ? (cleanContent ?? content ?? '')
              : (cleanContent ?? content),
          imageUrl: imageUrl,
        );

    try {
      await submission.timeout(InteractionBudgets.network);
      _showSubmissionSuccess(
        navigator: navigator,
        sheetRoute: sheetRoute,
        l10n: l10n,
      );
    } on TimeoutException catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiContactDeveloperSubmitTimedOut,
        fields: {
          'includeDiagnostics': LogValue.flag(_attachDiagnostics),
          'includeLogs': LogValue.flag(_attachLogText),
        },
        error: error,
        stackTrace: stackTrace,
      );
      _showUnknownOutcome(navigator: navigator, l10n: l10n);
      await _observeTimedOutSubmission(
        submission,
        navigator: navigator,
        sheetRoute: sheetRoute,
        l10n: l10n,
      );
    } catch (error, stackTrace) {
      final outcomeUnknown = !_isConfirmedFailure(error);
      AppLogger.instance.event(
        outcomeUnknown
            ? LogEvents.uiContactDeveloperSubmitTimedOut
            : LogEvents.uiContactDeveloperSubmitFailed,
        fields: {
          'includeDiagnostics': LogValue.flag(_attachDiagnostics),
          'includeLogs': LogValue.flag(_attachLogText),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (outcomeUnknown) {
        _showUnknownOutcome(navigator: navigator, l10n: l10n);
      } else {
        _showConfirmedFailure(navigator: navigator, l10n: l10n);
      }
    }
  }

  Future<void> _observeTimedOutSubmission(
    Future<void> submission, {
    required NavigatorState navigator,
    required ModalRoute<dynamic>? sheetRoute,
    required AppLocalizations l10n,
  }) async {
    try {
      await submission;
      _showSubmissionSuccess(
        navigator: navigator,
        sheetRoute: sheetRoute,
        l10n: l10n,
      );
    } catch (error, stackTrace) {
      final outcomeUnknown = !_isConfirmedFailure(error);
      AppLogger.instance.event(
        outcomeUnknown
            ? LogEvents.uiContactDeveloperSubmitTimedOut
            : LogEvents.uiContactDeveloperSubmitFailed,
        fields: {
          'includeDiagnostics': LogValue.flag(_attachDiagnostics),
          'includeLogs': LogValue.flag(_attachLogText),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (!outcomeUnknown) {
        _showConfirmedFailure(navigator: navigator, l10n: l10n);
      }
    }
  }

  bool _isConfirmedFailure(Object error) =>
      error is DeveloperContactSubmissionException &&
      (error.code == 'processor_rejected' || error.code == 'submission_failed');

  void _showSubmissionSuccess({
    required NavigatorState navigator,
    required ModalRoute<dynamic>? sheetRoute,
    required AppLocalizations l10n,
  }) {
    if (mounted && sheetRoute?.isCurrent == true && !_outcomeUnknown) {
      setState(() {
        _submitting = false;
        _sent = true;
      });
      return;
    }
    if (mounted && sheetRoute?.isCurrent == true) {
      navigator.pop();
    }
    if (navigator.mounted) {
      AppFeedback.success(navigator.context, l10n.contactDeveloperSubmitted);
    }
  }

  void _showUnknownOutcome({
    required NavigatorState navigator,
    required AppLocalizations l10n,
  }) {
    _outcomeUnknown = true;
    if (navigator.mounted) {
      AppFeedback.warning(
        navigator.context,
        l10n.contactDeveloperSubmitUnconfirmed,
      );
    }
  }

  void _showConfirmedFailure({
    required NavigatorState navigator,
    required AppLocalizations l10n,
  }) {
    if (navigator.mounted) {
      AppFeedback.error(navigator.context, l10n.contactDeveloperSubmitFailed);
    }
    if (mounted) {
      setState(() => _submitting = false);
    }
  }

  String? get _reportContent {
    final content = widget.contentOverride ?? widget.message?.content;
    final l10n = AppLocalizations.of(context)!;
    final readable = content != null && widget.message?.role.name == 'assistant'
        ? uiBlocksToPlainText(
            content,
            style: UiPlainTextStyle.plain,
            prosLabel: l10n.uiBlockPros,
            consLabel: l10n.uiBlockCons,
          )
        : content;
    final trimmed = readable?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  String? _cleanReportContent(String? content) {
    if (content == null) return null;
    final imageUrl = extractImageUrl(
      widget.contentOverride ?? widget.message?.content ?? '',
    );
    if (imageUrl == null) return content;
    final cleanText = getCleanTextContent(content).trim();
    return cleanText.isEmpty ? null : cleanText;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    if (_sent) {
      return Semantics(
        container: true,
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(AppIcons.check, size: 48, color: context.chroma.success),
              const SizedBox(height: AppSpacing.l),
              Text(
                l10n.contactDeveloperSubmitted,
                style: AppTypography.sheetTitle.copyWith(
                  color: context.chroma.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.xl),
              Interactive(
                style: InteractiveStyle.cta,
                onTap: () => Navigator.pop(context),
                semanticLabel: l10n.close,
                child: Text(l10n.close),
              ),
            ],
          ),
        ),
      );
    }
    final content = _reportContent;
    final imageUrl = content == null
        ? null
        : extractImageUrl(
            widget.contentOverride ?? widget.message?.content ?? '',
          );
    final preview =
        _cleanReportContent(content) ??
        (imageUrl == null ? null : l10n.generatedImage);
    final reportMode = widget.initialReason == ContactReason.reportAiContent;
    final reasons = reportMode
        ? [
            ContactReason.reportAiContent,
            ..._availableReasons.where(
              (reason) => reason != ContactReason.reportAiContent,
            ),
          ]
        : _availableReasons;
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Semantics(
      container: true,
      label: reportMode ? l10n.report : l10n.contactDeveloperTitle,
      child: Padding(
        padding: EdgeInsets.only(bottom: bottomInset),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height * 0.88,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsetsDirectional.fromSTEB(
                    AppSpacing.l,
                    AppSpacing.l,
                    AppSpacing.l,
                    0,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _Header(
                        title: reportMode
                            ? l10n.report
                            : l10n.contactDeveloperTitle,
                        report: reportMode,
                        onClose: () => Navigator.pop(context),
                      ),
                      const SizedBox(height: AppSpacing.s),
                      Text(
                        content == null
                            ? l10n.contactDeveloperIntro
                            : l10n.contactDeveloperMessageIntro,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.m),
                      _SectionLabel(label: l10n.contactDeveloperReasonLabel),
                      const SizedBox(height: AppSpacing.s),
                      LayoutBuilder(
                        builder: (context, constraints) => Semantics(
                          role: SemanticsRole.radioGroup,
                          container: true,
                          explicitChildNodes: true,
                          child: Wrap(
                            spacing: AppSpacing.s,
                            runSpacing: AppSpacing.xs,
                            children: [
                              for (final reason in reasons)
                                ConstrainedBox(
                                  constraints: BoxConstraints(
                                    maxWidth: constraints.maxWidth,
                                  ),
                                  child: _ReasonChip(
                                    label: _reasonLabel(l10n, reason),
                                    icon: _reasonIcon(reason),
                                    selected: _reason == reason,
                                    onTap: _submitting
                                        ? null
                                        : () =>
                                              setState(() => _reason = reason),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.m),
                      _SectionLabel(label: l10n.contactDeveloperEmailLabel),
                      const SizedBox(height: AppSpacing.s),
                      Semantics(
                        label: l10n.contactDeveloperEmailLabel,
                        child: TextFormField(
                          key: _emailKey,
                          controller: _emailController,
                          focusNode: _emailFocusNode,
                          enabled: !_submitting,
                          keyboardType: TextInputType.emailAddress,
                          textInputAction: TextInputAction.next,
                          autofillHints: const [AutofillHints.email],
                          autocorrect: false,
                          enableSuggestions: false,
                          maxLength:
                              DeveloperContactPayload.maxReplyEmailCharacters,
                          maxLengthEnforcement: MaxLengthEnforcement.none,
                          autovalidateMode: AutovalidateMode.onUserInteraction,
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return l10n.emailRequired;
                            }
                            return DeveloperContactPayload.isValidReplyEmail(
                                  value,
                                )
                                ? null
                                : l10n.invalidEmail;
                          },
                          decoration: InputDecoration(
                            helperText: l10n.contactDeveloperEmailHint,
                            helperMaxLines: 3,
                            errorMaxLines: 3,
                            counterText: '',
                          ),
                        ),
                      ),
                      if (preview != null) ...[
                        const SizedBox(height: AppSpacing.m),
                        _SectionLabel(
                          label: l10n.contactDeveloperMessagePreview,
                        ),
                        const SizedBox(height: AppSpacing.s),
                        _PreviewBox(text: preview),
                      ],
                      const SizedBox(height: AppSpacing.m),
                      _SectionLabel(label: l10n.contactDeveloperDetailsLabel),
                      const SizedBox(height: AppSpacing.s),
                      TextField(
                        controller: _detailsController,
                        enabled: !_submitting,
                        maxLines: 4,
                        maxLength:
                            DeveloperContactPayload.maxUserNoteCharacters,
                        maxLengthEnforcement: MaxLengthEnforcement.enforced,
                        cursorColor: context.chroma.accent,
                        style: AppTypography.controlValue.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                        decoration: InputDecoration(
                          hintText: l10n.contactDeveloperDetailsHint,
                          hintStyle: AppTypography.controlValue.copyWith(
                            color: context.chroma.textDisabled,
                          ),
                          filled: true,
                          fillColor: context.chroma.surfaceRaised,
                          counterStyle: AppTypography.supporting.copyWith(
                            color: context.chroma.textDisabled,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(AppRadius.s),
                            borderSide: BorderSide(
                              color: context.chroma.borderSubtle,
                            ),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(AppRadius.s),
                            borderSide: BorderSide(
                              color: context.chroma.borderSubtle,
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(AppRadius.s),
                            borderSide: BorderSide(
                              color: context.chroma.accent,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      _AttachmentToggle(
                        label: l10n.contactDeveloperAttachLogs,
                        note: l10n.contactDeveloperAttachLogsNote,
                        value: _attachDiagnostics,
                        enabled: !_submitting,
                        onChanged: (value) =>
                            setState(() => _attachDiagnostics = value),
                      ),
                      _AttachmentToggle(
                        label: l10n.contactDeveloperAttachLogText,
                        note: l10n.contactDeveloperAttachLogTextNote,
                        value: _attachLogText,
                        enabled: !_submitting,
                        onChanged: (value) =>
                            setState(() => _attachLogText = value),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      _PrivacyNotice(text: l10n.contactDeveloperPrivacyNote),
                      const SizedBox(height: AppSpacing.s),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: Wrap(
                  alignment: WrapAlignment.end,
                  runAlignment: WrapAlignment.end,
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.s,
                  children: [
                    IntrinsicWidth(
                      child: Interactive(
                        style: InteractiveStyle.action,
                        onTap: _submitting
                            ? null
                            : () => Navigator.pop(context),
                        enabled: !_submitting,
                        semanticLabel: l10n.cancel,
                        child: Text(
                          l10n.cancel,
                          style: AppTypography.compactLabel,
                        ),
                      ),
                    ),
                    IntrinsicWidth(
                      child: Interactive(
                        style: InteractiveStyle.cta,
                        onTap: _submitting ? null : _submit,
                        enabled: !_submitting,
                        semanticLabel: l10n.contactDeveloperSubmit,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (_submitting)
                              SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: context.chroma.onAccent,
                                ),
                              )
                            else
                              const Icon(AppIcons.send, size: 16),
                            const SizedBox(width: AppSpacing.s),
                            Flexible(
                              child: Text(
                                _submitting
                                    ? l10n.contactDeveloperSubmitting
                                    : l10n.contactDeveloperSubmit,
                                textAlign: TextAlign.center,
                                style: AppTypography.controlValue.copyWith(
                                  color: context.chroma.onAccent,
                                  fontWeight: FontWeight.w700,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReasonChip extends StatelessWidget {
  const _ReasonChip({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData? icon;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final labelSize = AppTypography.pillLabel.fontSize!;
    if (MediaQuery.textScalerOf(context).scale(labelSize) <= labelSize) {
      return PillChip(label: label, icon: icon, on: selected, onTap: onTap);
    }

    // PillChip's internal Row cannot give long scaled labels a line break.
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 34),
        child: Interactive(
          style: InteractiveStyle.pill,
          active: selected,
          enabled: onTap != null,
          onTap: onTap,
          semanticLabel: label,
          semanticSelected: selected,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon case final value?) ...[
                Icon(value, size: 14),
                const SizedBox(width: 6),
              ],
              Flexible(child: Text(label, style: AppTypography.pillLabel)),
            ],
          ),
        ),
      ),
    );
  }
}

IconData? _reasonIcon(ContactReason reason) => switch (reason) {
  ContactReason.bug => AppIcons.bugReportOutlined,
  ContactReason.featureRequest => AppIcons.lightbulb,
  ContactReason.question => AppIcons.helpOutline,
  ContactReason.reportAiContent => AppIcons.flag,
  _ => null,
};

class _Header extends StatelessWidget {
  const _Header({
    required this.title,
    required this.onClose,
    this.report = false,
  });

  final String title;
  final VoidCallback onClose;
  final bool report;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        if (report) ...[
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              color: context.chroma.accentContainer,
              borderRadius: BorderRadius.circular(AppRadius.s),
            ),
            child: Icon(
              AppIcons.flag,
              size: 18,
              color: context.chroma.accentInk,
            ),
          ),
          const SizedBox(width: AppSpacing.s),
        ],
        Expanded(
          child: Text(
            title,
            style: AppTypography.sectionTitle.copyWith(
              color: context.chroma.textPrimary,
            ),
          ),
        ),
        Interactive(
          style: InteractiveStyle.icon,
          onTap: onClose,
          semanticLabel: MaterialLocalizations.of(context).closeButtonTooltip,
          child: const Icon(AppIcons.close, size: 18),
        ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Text(
      label,
      style: AppTypography.compactLabel.copyWith(
        fontWeight: FontWeight.w700,
        color: context.chroma.textSecondary,
      ),
    );
  }
}

class _AttachmentToggle extends StatelessWidget {
  const _AttachmentToggle({
    required this.label,
    required this.note,
    required this.value,
    required this.enabled,
    required this.onChanged,
  });

  final String label;
  final String note;
  final bool value;
  final bool enabled;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      container: true,
      toggled: value,
      label: '$label, ${value ? l10n.enabled : l10n.disabled}',
      child: InkWell(
        onTap: enabled ? () => onChanged(!value) : null,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: SizedBox(
                width: 44,
                height: 44,
                child: Checkbox(
                  value: value,
                  onChanged: enabled
                      ? (next) => onChanged(next ?? false)
                      : null,
                  activeColor: context.chroma.accent,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: AppSpacing.s),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: AppTypography.controlValue.copyWith(
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    Text(
                      note,
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PreviewBox extends StatelessWidget {
  const _PreviewBox({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: Text(
        text,
        maxLines: 5,
        overflow: TextOverflow.ellipsis,
        style: AppTypography.supporting.copyWith(
          color: context.chroma.textSecondary,
        ),
      ),
    );
  }
}

class _PrivacyNotice extends StatelessWidget {
  const _PrivacyNotice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          AppIcons.shieldOutlined,
          size: 15,
          color: context.chroma.textTertiary,
        ),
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

/// Reasons a user may pick. "Billing or subscription" is dropped on builds
/// that sell no subscription — there is no billing relationship to contact
/// about. The enum value stays; flip `AppConfig.kSubscriptionsEnabled` and
/// the reason returns.
List<ContactReason> get _availableReasons => [
  for (final reason in ContactReason.values)
    if (reason != ContactReason.billing || PaywallCopy.showPaidFeatureReminders)
      reason,
];

String _reasonLabel(AppLocalizations l10n, ContactReason reason) {
  return switch (reason) {
    ContactReason.bug => l10n.contactReasonBug,
    ContactReason.featureRequest => l10n.contactReasonFeatureRequest,
    ContactReason.question => l10n.contactReasonQuestion,
    ContactReason.feedback => l10n.contactReasonFeedback,
    ContactReason.billing => l10n.contactReasonBilling,
    ContactReason.reportAiContent => l10n.contactReasonReportContent,
    ContactReason.other => l10n.contactReasonOther,
  };
}
