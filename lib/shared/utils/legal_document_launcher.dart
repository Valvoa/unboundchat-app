// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/config/app_config.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/errors/exceptions.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../widgets/app_feedback.dart';
import 'guarded_action.dart';

/// The app's published legal destinations, never an authorization callback.
enum LegalDocument {
  terms,
  privacy;

  String get url => switch (this) {
    terms => AppConfig.termsOfServiceUrl,
    privacy => AppConfig.privacyPolicyUrl,
  };
}

enum _LegalLaunchFailure { browserUnavailable, refused, unconfirmed }

final class _LegalDocumentLaunchException
    with LoggableError
    implements Exception {
  const _LegalDocumentLaunchException(this.failure);
  final _LegalLaunchFailure failure;

  @override
  String get errorCode => switch (failure) {
    _LegalLaunchFailure.browserUnavailable => 'legal_browser_unavailable',
    _LegalLaunchFailure.refused => 'legal_launch_refused',
    _LegalLaunchFailure.unconfirmed => 'legal_launch_unconfirmed',
  };
}

/// Opens the exact published document and offers its public URL on failure.
/// An OS acknowledgement does not certify browser navigation or page content.
Future<void> openLegalDocument(
  BuildContext context,
  LegalDocument document,
) async {
  if (document.url.isEmpty) {
    AppFeedback.info(context, AppLocalizations.of(context)!.notConfigured);
    return;
  }
  var failure = _LegalLaunchFailure.unconfirmed;
  final fields = <String, LogValue>{
    'document': LogValue.name(document),
    'phase': LogValue.token('external_launch'),
  };
  final launched = await runGuardedAction<bool>(
    context,
    event: LogEvents.uiActionFailed,
    within: InteractionBudgets.network,
    fields: fields,
    action: () async {
      try {
        final opened = await launchUrl(
          Uri.parse(document.url),
          mode: LaunchMode.externalApplication,
        );
        if (opened) return true;
        failure = _LegalLaunchFailure.browserUnavailable;
        fields['reason'] = LogValue.token('browser_unavailable');
        throw _LegalDocumentLaunchException(failure);
      } on MissingPluginException catch (error, stackTrace) {
        failure = _LegalLaunchFailure.refused;
        fields['reason'] = LogValue.token('integration_unavailable');
        fields['platformError'] = LogValue.errorType(error);
        Error.throwWithStackTrace(
          _LegalDocumentLaunchException(failure),
          stackTrace,
        );
      } on PlatformException catch (error, stackTrace) {
        failure = _LegalLaunchFailure.refused;
        fields['reason'] = LogValue.token(
          error.code == 'channel-error'
              ? 'integration_unavailable'
              : 'os_refused',
        );
        // Pinned Windows plugin exposes only this terminal numeric status.
        // Retain no surrounding platform message or authorization URL.
        if (error.code == 'open_error') {
          final match = RegExp(
            r': ShellExecute error code ([0-9]+)$',
          ).firstMatch(error.message ?? '');
          final status = int.tryParse(match?.group(1) ?? '');
          if (status != null && status >= 0 && status <= 32) {
            fields['nativeStatus'] = LogValue.count(status);
          }
        }
        Error.throwWithStackTrace(
          _LegalDocumentLaunchException(failure),
          stackTrace,
        );
      }
    },
  );
  if (launched == true || !context.mounted) return;
  final l10n = AppLocalizations.of(context)!;
  final message = switch (failure) {
    _LegalLaunchFailure.browserUnavailable =>
      l10n.legalDocumentBrowserUnavailable(document.url),
    _LegalLaunchFailure.refused => l10n.legalDocumentOpenFailed(document.url),
    _LegalLaunchFailure.unconfirmed => l10n.legalDocumentOpenUnconfirmed(
      document.url,
    ),
  };
  AppFeedback.show(
    context,
    message: message,
    level: FeedbackLevel.error,
    actionLabel: l10n.copy,
    onAction: () => _copyLegalDocumentUrl(context, document),
  );
}

Future<void> _copyLegalDocumentUrl(
  BuildContext context,
  LegalDocument document,
) async {
  final copied = await runGuardedAction<bool>(
    context,
    event: LogEvents.uiActionFailed,
    within: InteractionBudgets.storage,
    fields: {
      'document': LogValue.name(document),
      'phase': LogValue.token('copy_link'),
    },
    failureMessage: (l10n) => l10n.hermesCopyFailed,
    action: () async {
      await Clipboard.setData(ClipboardData(text: document.url));
      return true;
    },
  );
  if (copied == true && context.mounted) {
    AppFeedback.show(
      context,
      message: AppLocalizations.of(context)!.copiedToClipboard,
      level: FeedbackLevel.success,
    );
  }
}
