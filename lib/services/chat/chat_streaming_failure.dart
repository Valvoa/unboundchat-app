// SPDX-License-Identifier: MIT
part of 'chat_streaming_service.dart';

/// Machine-readable reason why a streaming turn stopped.
///
/// The session error remains the fallback used by older callers. This value
/// keeps attachment details typed so the UI can render them in its current
/// locale and a failed response can store the same safe metadata.
enum StreamingFailureKind {
  historyAttachment,
  localDataChanged,
  privacyAdmission,
}

/// Typed failure data persisted with a failed response and localized by its UI.
final class StreamingFailure {
  StreamingFailure.historyAttachment(ChatHistoryAttachmentException error)
    : kind = StreamingFailureKind.historyAttachment,
      attachmentReason = error.reason,
      admissionFailure = null,
      fileNames = List.unmodifiable(error.fileNames),
      attachmentIds = List.unmodifiable(error.attachmentIds);

  const StreamingFailure.localDataChanged()
    : kind = StreamingFailureKind.localDataChanged,
      attachmentReason = null,
      admissionFailure = null,
      fileNames = const [],
      attachmentIds = const [];

  const StreamingFailure.privacyAdmission(this.admissionFailure)
    : kind = StreamingFailureKind.privacyAdmission,
      attachmentReason = null,
      fileNames = const [],
      attachmentIds = const [];

  final StreamingFailureKind kind;
  final ChatHistoryAttachmentFailure? attachmentReason;
  final AiTransferAdmissionFailure? admissionFailure;
  final List<String> fileNames;

  /// Local ids of the missing attachments, so recovery can act on them.
  final List<int> attachmentIds;

  String get messageMetadataJson => jsonEncode({
    'streamingFailure': {
      'type': switch (kind) {
        StreamingFailureKind.historyAttachment => 'historyAttachment',
        StreamingFailureKind.localDataChanged => 'localDataChanged',
        StreamingFailureKind.privacyAdmission => 'privacyAdmission',
      },
      if (admissionFailure != null) 'admissionFailure': admissionFailure!.name,
      if (attachmentReason case final reason?)
        'reason': switch (reason) {
          ChatHistoryAttachmentFailure.missing => 'missing',
          ChatHistoryAttachmentFailure.incompatible => 'incompatible',
          ChatHistoryAttachmentFailure.tooLarge => 'tooLarge',
          ChatHistoryAttachmentFailure.unreadable => 'unreadable',
          ChatHistoryAttachmentFailure.extractionFailed => 'extractionFailed',
          ChatHistoryAttachmentFailure.contextTooLarge => 'contextTooLarge',
        },
      if (fileNames.isNotEmpty) 'fileNames': fileNames,
      if (attachmentIds.isNotEmpty) 'attachmentIds': attachmentIds,
    },
  });
}
