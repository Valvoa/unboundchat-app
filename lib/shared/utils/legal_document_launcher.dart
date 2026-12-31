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

/// The public pages of the project: the code, and how to take part.
enum ProjectPage {
  sourceCode(AppConfig.sourceCodeUrl),
  contributing(AppConfig.contributingUrl);

  const ProjectPage(this.url);
  final String url;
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
Future<void> openLegalDocument(
  BuildContext context,
  LegalDocument document,
) async {
  if (document.url.isEmpty) {
    AppFeedback.info(context, AppLocalizations.of(context)!.notConfigured);
    return;
  }
  await openPublishedPage(context, document, document.url);
}

/// Opens a page we publish in the browser. On failure it says so and offers
/// [url] to copy. [page] names it in diagnostics; the address is never logged.
///
/// [onOpened] runs on confirmed handoff even after timeout or disposal.
/// The return value reflects confirmation while the caller was still active.
Future<bool> openPublishedPage(
  BuildContext context,
  Enum page,
  String url, {
  VoidCallback? onOpened,
}) async {
  var failure = _LegalLaunchFailure.unconfirmed;
  final fields = <String, LogValue>{
    'document': LogValue.name(page),
    'phase': LogValue.token('external_launch'),
  };
  final launched = await runGuardedAction<bool>(
    context,
    event: LogEvents.uiActionFailed,
    localOnly: page is ProjectPage,
    within: InteractionBudgets.network,
    fields: fields,
    action: () async {
      try {
        final opened = await launchUrl(
          Uri.parse(url),
          mode: LaunchMode.externalApplication,
        );
        if (opened) {
          // A confirmed handoff outlives the initiating widget and deadline.
          onOpened?.call();
          return true;
        }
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
  if (launched == true) return true;
  if (!context.mounted) return false;
  final l10n = AppLocalizations.of(context)!;
  final message = switch (failure) {
    _LegalLaunchFailure.browserUnavailable =>
      l10n.legalDocumentBrowserUnavailable(url),
    _LegalLaunchFailure.refused => l10n.legalDocumentOpenFailed(url),
    _LegalLaunchFailure.unconfirmed => l10n.legalDocumentOpenUnconfirmed(url),
  };
  AppFeedback.show(
    context,
    message: message,
    level: FeedbackLevel.error,
    actionLabel: l10n.copy,
    onAction: () => _copyPublishedUrl(context, page, url),
  );
  return false;
}

Future<void> _copyPublishedUrl(
  BuildContext context,
  Enum page,
  String url,
) async {
  final copied = await runGuardedAction<bool>(
    context,
    event: LogEvents.uiActionFailed,
    localOnly: page is ProjectPage,
    within: InteractionBudgets.storage,
    fields: {
      'document': LogValue.name(page),
      'phase': LogValue.token('copy_link'),
    },
    failureMessage: (l10n) => l10n.hermesCopyFailed,
    action: () async {
      await Clipboard.setData(ClipboardData(text: url));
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
