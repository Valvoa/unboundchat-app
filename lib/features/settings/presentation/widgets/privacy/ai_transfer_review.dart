// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../../core/errors/exceptions.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../l10n/app_localizations.dart';
import '../../../../../shared/utils/app_overlays.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../data/providers/ai_transfer_review_provider.dart';

import '../settings_row.dart';
import '../dialog_primitives.dart';

String aiTransferPurposeLabel(
  AppLocalizations l10n,
  AiTransferPurpose purpose,
) => switch (purpose) {
  AiTransferPurpose.chat => l10n.aiSharingPurposeChat,
  AiTransferPurpose.title => l10n.aiSharingPurposeTitle,
  AiTransferPurpose.transcription => l10n.aiSharingPurposeTranscription,
  AiTransferPurpose.speech => l10n.aiSharingPurposeSpeech,
  AiTransferPurpose.search => l10n.aiSharingPurposeSearch,
  AiTransferPurpose.agent => l10n.aiSharingPurposeAgent,
  AiTransferPurpose.ocr => l10n.aiSharingPurposeOcr,
};

String _dataLabel(AppLocalizations l10n, AiTransferData data) => switch (data) {
  AiTransferData.text => l10n.aiSharingDataText,
  AiTransferData.history => l10n.aiSharingDataHistory,
  AiTransferData.instructions => l10n.aiSharingDataInstructions,
  AiTransferData.image => l10n.aiSharingDataImage,
  AiTransferData.document => l10n.aiSharingDataDocument,
  AiTransferData.audio => l10n.aiSharingDataAudio,
  AiTransferData.memory => l10n.aiSharingDataMemory,
  AiTransferData.toolResult => l10n.aiSharingDataToolResult,
};

/// Caller invokes this before starting any content request in the reviewed bundle.
Future<bool> reviewAiTransfers(
  BuildContext context,
  ProviderContainer container,
  List<AiTransferReviewRequest> requests, {
  required bool Function() callerIsCurrent,
}) async {
  final l10n = AppLocalizations.of(context)!;
  AiTransferReviewPlan? plan;
  try {
    plan = await prepareAiTransferReview(
      container,
      requests,
      callerIsCurrent: callerIsCurrent,
    );
  } catch (error) {
    reportAiTransferReviewFailure(error, 'ai_transfer_review');
    if (context.mounted) {
      AppFeedback.warning(context, l10n.aiSharingReviewFailed);
    }
    return false;
  }
  if (!context.mounted || !callerIsCurrent()) return false;
  if (plan == null || plan.entries.isEmpty) return true;
  return await showAppDialog<bool>(
        context: context,
        builder: (_) => AiTransferReviewDialog(plan: plan!),
      ) ??
      false;
}

class AiTransferReviewDialog extends StatefulWidget {
  const AiTransferReviewDialog({super.key, required this.plan});
  final AiTransferReviewPlan plan;
  @override
  State<AiTransferReviewDialog> createState() => AiTransferReviewDialogState();
}

class AiTransferReviewDialogState extends State<AiTransferReviewDialog> {
  bool _saving = false;
  String? _error;
  Future<void> _allow() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final allowed = await widget.plan.approve();
      if (!mounted) return;
      if (allowed) {
        Navigator.of(context).pop(true);
      } else {
        setState(
          () => _error = AppLocalizations.of(context)!.aiSharingReviewFailed,
        );
      }
    } catch (error) {
      reportAiTransferReviewFailure(error, 'ai_transfer_review');
      if (mounted) {
        setState(
          () => _error = AppLocalizations.of(context)!.aiSharingSaveUncertain,
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      canPop: !_saving,
      child: AppDialog(
        title: l10n.aiSharingTitle,
        body: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(l10n.aiSharingDescription),
              if (widget.plan.entries.any((entry) => entry.condition != null))
                Text(l10n.aiSharingContextMayShorten),
              for (final entry in widget.plan.entries) ...[
                const SizedBox(height: AppSpacing.l),
                if (entry.condition != null)
                  Text(switch (entry.condition!) {
                    AiTransferReviewCondition.earlierFilesIncluded =>
                      l10n.aiSharingEarlierFilesIncluded,
                    AiTransferReviewCondition.earlierFilesOmitted =>
                      l10n.aiSharingEarlierFilesOmitted,
                  }),
                _ScopeDisclosure(scope: entry.scope),
                if (entry.route.automaticPdfOcr)
                  Text(l10n.aiSharingAutomaticPdfOcr)
                else if (entry.route.pdfEngine == 'mistral-ocr')
                  Text(l10n.aiSharingParserCharges),
              ],
              if (_error != null)
                Semantics(
                  liveRegion: true,
                  child: Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.l),
                    child: Text(_error!),
                  ),
                ),
            ],
          ),
        ),
        actions: [
          AppDialogButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
            label: l10n.aiSharingNotNow,
            variant: AppDialogButtonVariant.ghost,
          ),
          AppDialogButton(
            onPressed: _saving ? null : _allow,
            label: l10n.aiSharingAllow,
          ),
        ],
      ),
    );
  }
}

class _ScopeDisclosure extends StatelessWidget {
  const _ScopeDisclosure({required this.scope});
  final AiTransferConsentScope scope;
  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final hosts = scope.recipients
        .where((recipient) => recipient.id.startsWith('openrouter:'))
        .toList();
    final visible = scope.recipients.where(
      (recipient) => !recipient.id.startsWith('openrouter:'),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Semantics(
          header: true,
          child: Text(
            aiTransferPurposeLabel(l10n, scope.purpose),
            style: Theme.of(context).textTheme.titleMedium,
          ),
        ),
        Text(
          AiTransferData.values
              .where(scope.data.contains)
              .map((data) => _dataLabel(l10n, data))
              .join(', '),
        ),
        const SizedBox(height: AppSpacing.s),
        for (final recipient in visible) Text(recipient.name),
        if (scope.destination == 'openrouter') Text(l10n.aiSharingRouter),
        if (hosts.isNotEmpty)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            title: Text(l10n.aiSharingRecipients(hosts.length)),
            children: [
              for (final host in hosts)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text(host.name),
                  ),
                ),
            ],
          ),
      ],
    );
  }
}

/// Saved permissions for ordinary provider consent on Apple.
class AiTransferSettingsTile extends ConsumerWidget {
  const AiTransferSettingsTile({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(aiTransferConsentApplePlatformProvider)) {
      return const SizedBox.shrink();
    }
    final l10n = AppLocalizations.of(context)!;
    return SettingsRow(
      icon: AppIcons.privacyTip,
      title: l10n.aiSharingSettingsTitle,
      subtitle: l10n.aiSharingSettingsSubtitle,
      onTap: () => showAppDialog<void>(
        context: context,
        builder: (_) => const _PermissionsDialog(),
      ),
    );
  }
}

class _PermissionsDialog extends ConsumerStatefulWidget {
  const _PermissionsDialog();
  @override
  ConsumerState<_PermissionsDialog> createState() => _PermissionsDialogState();
}

class _PermissionsDialogState extends ConsumerState<_PermissionsDialog> {
  bool _busy = false;
  String? _message;
  late final AiTransferPermissionSession _session;
  @override
  void initState() {
    super.initState();
    _session = AiTransferPermissionSession(
      ProviderScope.containerOf(context, listen: false),
    );
  }

  Future<void> _revoke([AiTransferConsentScope? scope]) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await _session.revoke(scope: scope);
      if (mounted && _session.isCurrent) {
        setState(
          () => _message = AppLocalizations.of(context)!.aiSharingRevoked,
        );
      }
      // log-hygiene: ignore reported by reportAiTransferReviewFailure below
    } catch (error) {
      reportAiTransferReviewFailure(error, 'ai_transfer_review');
      if (mounted && _session.isCurrent) {
        setState(
          () =>
              _message = AppLocalizations.of(context)!.aiSharingRevokeUncertain,
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final scopes = ref.watch(aiTransferSavedScopesProvider);
    if (!_session.isCurrent) {
      return AppDialog(
        title: l10n.aiSharingSettingsTitle,
        body: Text(l10n.aiSharingReviewFailed),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(l10n.close),
          ),
        ],
      );
    }
    return AppDialog(
      title: l10n.aiSharingSettingsTitle,
      body: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            scopes.when(
              loading: () => const CircularProgressIndicator(),
              error: (error, _) {
                AppLogger.instance.event(
                  LogEvents.uiSectionUnavailable,
                  fields: {
                    'entityKind': LogValue.token('ai_transfer_review'),
                    'errorRuntimeType': LogValue.errorType(error),
                    'errorCode': LogValue.errorCode(
                      AppErrorCode.asyncReadFailed,
                    ),
                  },
                  error: error,
                );
                return Text(l10n.aiSharingRevokeUncertain);
              },
              data: (values) => Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (values.isEmpty) Text(l10n.aiSharingNoPermissions),
                  for (final scope in values) ...[
                    _ScopeDisclosure(scope: scope),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        onPressed: _busy ? null : () => _revoke(scope),
                        child: Text(l10n.aiSharingRevoke),
                      ),
                    ),
                    const Divider(),
                  ],
                ],
              ),
            ),
            if (_message != null)
              Semantics(liveRegion: true, child: Text(_message!)),
          ],
        ),
      ),
      actions: [
        if (scopes.asData?.value.isNotEmpty ?? false)
          TextButton(
            onPressed: _busy ? null : () => _revoke(),
            child: Text(l10n.aiSharingRevokeAll),
          ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.close),
        ),
      ],
    );
  }
}
