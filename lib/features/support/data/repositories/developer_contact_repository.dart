// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/network/http_client_factory.dart';
import '../../../../core/config/locale_provider.dart';
import '../../../../core/constants/api_constants.dart';
import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/analytics/analytics_providers.dart';
import '../../../../services/analytics/analytics_service.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../domain/developer_contact.dart';

/// Test seam: sends the exact native support payload. Overriding this bypasses
/// the network so tests can capture the outgoing fields.
typedef DeveloperContactSend =
    Future<void> Function(Map<String, dynamic> fields);

/// Wraps a failure to submit a contact-developer message.
class DeveloperContactSubmissionException
    with LoggableError
    implements Exception {
  const DeveloperContactSubmissionException(this.code);

  const DeveloperContactSubmissionException.processorRejected()
    : code = 'processor_rejected';

  const DeveloperContactSubmissionException.submissionOutcomeUnknown()
    : code = 'submission_outcome_unknown';

  final String code;

  @override
  String get errorCode => switch (code) {
    'submission_failed' => AppErrorCode.supportSubmissionFailed,
    'processor_rejected' => AppErrorCode.supportProcessorRejected,
    'submission_outcome_unknown' =>
      AppErrorCode.supportSubmissionOutcomeUnknown,
    _ => AppErrorCode.supportSubmissionUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {'submissionCode': LogValue.token(code)};

  @override
  String toString() => 'DeveloperContactSubmissionException($code)';
}

/// Submits "Contact developer" messages through the bounded support Worker.
///
/// A user-entered reply email is required; no account identity is attached.
/// The public channel header classifies the strict native schema but is
/// not authentication. The person chooses two attachments separately:
/// `includeDiagnostics` sends only [AppLogger.projectSupportLogMetadata] of
/// the recent log tail (event names, error codes, times; no message text),
/// and `includeLogs` sends the log text of that tail, redacted at write time
/// and again by [AppLogger.getLogContent]. Neither is sent unless chosen.
class DeveloperContactRepository {
  DeveloperContactRepository({
    required AnalyticsService analytics,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    DeveloperContactSend? sendOverride,
    Future<String> Function()? logReader,
    String? locale,
    String? Function()? sessionIdProvider,
  }) : _analytics = analytics,
       _dio = dio ?? httpClientFactory(),
       _sendOverride = sendOverride,
       _locale = locale,
       _sessionIdProvider =
           sessionIdProvider ?? (() => AppLogger.instance.sessionId),
       // Read a little more than the email cap so the payload's own excerpt
       // logic still detects and flags truncation.
       _logReader =
           logReader ??
           (() => AppLogger.instance.getLogContent(
             tailChars: DeveloperContactPayload.maxLogCharactersEmail * 2,
           ));

  final AnalyticsService _analytics;
  final Dio _dio;
  final DeveloperContactSend? _sendOverride;
  final Future<String> Function() _logReader;
  final String? _locale;
  final String? Function() _sessionIdProvider;

  Future<void> submit({
    required String replyEmail,
    required ContactReason reason,
    required ContactSource source,
    required bool includeLogs,
    bool includeDiagnostics = false,
    String? userNote,
    Message? message,
    String? content,
    String? imageUrl,
  }) async {
    if (!DeveloperContactPayload.isValidReplyEmail(replyEmail)) {
      throw ArgumentError('A valid reply email is required');
    }
    // The anonymous, resettable install id joins a report to its telemetry and
    // crash rows. Account identifiers are never attached.

    String? logTail;
    if (includeLogs || includeDiagnostics) {
      try {
        logTail = await _logReader();
      } catch (_) {
        // Never fail a submission because logs could not be read; send the
        // message without them.
        AppLogger.instance.event(LogEvents.uiContactDeveloperLogsDegraded);
        logTail = null;
      }
    }
    // The log text leaves the device only on its own explicit choice;
    // diagnostics alone send the metadata-only projection of the same tail.
    final logs = includeLogs ? logTail : null;
    final diagnostics = includeDiagnostics && logTail != null
        ? AppLogger.projectSupportLogMetadata(logTail)
        : null;

    final report = DeveloperContactPayload.build(
      replyEmail: replyEmail,
      reason: reason,
      source: source,
      userNote: userNote,
      content: content ?? message?.content,
      imageUrl: imageUrl,
      logs: logs,
      logsIncluded: includeLogs,
      diagnostics: diagnostics,
      diagnosticsIncluded: includeDiagnostics,
      appVersion: _analytics.appVersion,
      platform: _analytics.platform,
      osVersion: _analytics.osVersion,
      locale: _locale,
      deviceId: _analytics.isEnabled ? _analytics.deviceId : null,
      sessionId: _analytics.isEnabled ? _sessionIdProvider() : null,
    );

    final fields = report.toSupportRequestFields();

    try {
      final sendOverride = _sendOverride;
      if (sendOverride != null) {
        await sendOverride(fields);
        return;
      }

      final response = await _dio.post<Map<String, dynamic>>(
        ApiConstants.supportEndpoint,
        data: fields,
        options: Options(
          contentType: 'application/json',
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            'X-Unbound-Support-Channel': 'native',
          },
        ),
      );
      final success =
          response.statusCode == 200 && response.data?['ok'] == true;
      if (!success) {
        throw const DeveloperContactSubmissionException.processorRejected();
      }
    } on DeveloperContactSubmissionException {
      AppLogger.instance.event(
        LogEvents.uiContactDeveloperSubmitDegraded,
        fields: {'result': LogValue.token('confirmed_rejection')},
      );
      rethrow;
    } on DioException catch (error) {
      final isConfirmedRejection =
          error.type == DioExceptionType.badResponse &&
          error.response?.statusCode != null;
      AppLogger.instance.event(
        LogEvents.uiContactDeveloperSubmitDegraded,
        fields: {
          'result': LogValue.token(
            isConfirmedRejection ? 'confirmed_rejection' : 'outcome_unknown',
          ),
        },
        error: error,
      );
      if (isConfirmedRejection) {
        throw const DeveloperContactSubmissionException.processorRejected();
      }
      throw const DeveloperContactSubmissionException.submissionOutcomeUnknown();
    } catch (_) {
      AppLogger.instance.event(
        LogEvents.uiContactDeveloperSubmitDegraded,
        fields: {'result': LogValue.token('outcome_unknown')},
      );
      throw const DeveloperContactSubmissionException.submissionOutcomeUnknown();
    }
  }
}

final developerContactRepositoryProvider = Provider<DeveloperContactRepository>(
  (ref) {
    ref.watch(localeProvider);
    final locale = ref
        .read(localeProvider.notifier)
        .getEffectiveLocale()
        .toLanguageTag();
    return DeveloperContactRepository(
      httpClientFactory: ref.watch(httpClientFactoryProvider),
      analytics: ref.watch(analyticsServiceProvider),
      locale: locale,
    );
  },
);
