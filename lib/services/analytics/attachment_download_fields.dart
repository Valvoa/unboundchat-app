// SPDX-License-Identifier: MIT
import '../../core/diagnostics/attachment_download_vocabulary.dart';
import '../../core/errors/exceptions.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../logging/socket_fault.dart';
import '../sync/remote_blob_store.dart'
    show RemoteBlobAction, RemoteBlobStoreFailureSubtype;

bool isAttachmentDownloadDiagnostic(String event) =>
    event == LogEvents.syncAttachmentDownloadDegraded.id ||
    event == LogEvents.syncAttachmentDownloadTimedOut.id;

final _blobActions = {
  for (final action in const [
    RemoteBlobAction.unknown,
    RemoteBlobAction.get,
    RemoteBlobAction.signDownload,
  ])
    LogValue.name(action).encoded,
};

final _blobFailureSubtypes = {
  for (final subtype in const [
    RemoteBlobStoreFailureSubtype.unknown,
    RemoteBlobStoreFailureSubtype.signTimeout,
    RemoteBlobStoreFailureSubtype.signHttp4xx,
    RemoteBlobStoreFailureSubtype.signHttp5xx,
    RemoteBlobStoreFailureSubtype.signContract,
    RemoteBlobStoreFailureSubtype.network,
    RemoteBlobStoreFailureSubtype.getNotFound,
    RemoteBlobStoreFailureSubtype.getAuth,
    RemoteBlobStoreFailureSubtype.getTimeout,
    RemoteBlobStoreFailureSubtype.getRateLimited,
    RemoteBlobStoreFailureSubtype.getHttp4xx,
    RemoteBlobStoreFailureSubtype.getHttp5xx,
  ])
    LogValue.name(subtype).encoded,
};

final _socketFaults = {
  for (final fault in SocketFaultKind.values) LogValue.name(fault).encoded,
};

final _countPattern = RegExp(r'^(0|[1-9][0-9]{0,18})$');
final _referencePattern = RegExp(r'^[0-9a-f]{10}$');
final _trailEntryPattern = RegExp(
  r'^([a-z0-9_]+\.[a-z0-9_]+\.[a-z0-9_]+)-(0|[1-9][0-9]{0,7})$',
);
final _trailEventIds = {for (final event in LogEvents.values) event.id};

/// Projects the fields after the logger's explicit, carried and trail budgets.
Map<String, dynamic>? attachmentDownloadDiagnosticFields(
  String event,
  Map<String, dynamic>? source,
) {
  if (source == null) return null;
  final timedOut = event == LogEvents.syncAttachmentDownloadTimedOut.id;
  final fields = <String, dynamic>{
    for (final entry in source.entries)
      entry.key: ?_field(entry.key, entry.value, timedOut: timedOut),
  };
  return fields.isEmpty ? null : fields;
}

String? _field(String key, Object? value, {required bool timedOut}) =>
    switch (key) {
      'stage' =>
        value == 'path_validation'
            ? 'path_validation'
            : attachmentDownloadStage(value),
      'errorCode' || 'errorRuntimeType' => switch (value) {
        AppErrorCode.remoteBlobSignRequestRejected =>
          AppErrorCode.remoteBlobSignRequestRejected,
        AppErrorCode.remoteBlobSignServiceFailed =>
          AppErrorCode.remoteBlobSignServiceFailed,
        AppErrorCode.operationTimedOut when timedOut =>
          AppErrorCode.operationTimedOut,
        AppErrorCode.providerTimeout when timedOut =>
          AppErrorCode.providerTimeout,
        _ => attachmentDownloadCode(value),
      },
      'store' => _oneOf(value, const {
        'primary_blob_download',
        'legacy_blob_download',
      }),
      'syncPhase' => _oneOf(value, const {'attachment_download', 'download'}),
      'blobAction' => _oneOf(value, _blobActions),
      'failureSubtype' => _oneOf(value, _blobFailureSubtypes),
      'socketFault' => _oneOf(value, _socketFaults),
      'runRef' when value == 'none' || value == 'malformed' => value as String,
      'runRef' || 'sourceFailureRef' =>
        value is String && _referencePattern.hasMatch(value) ? value : null,
      'retriable' ||
      'generationPath' ||
      'ownerMatches' => _oneOf(value, const {'true', 'false'}),
      'validatorVersion' ||
      'segmentCount' ||
      'carriedFieldsDropped' => _count(value),
      'httpStatus' => _count(value, min: 100, max: 599),
      'reason' when timedOut => _oneOf(value, const {
        'deadline_exceeded',
        AppErrorCode.providerTimeout,
        AppErrorCode.operationTimedOut,
      }),
      'elapsedMs' when timedOut => _count(value),
      'timedOut' when timedOut && value == 'true' => 'true',
      'trail' => value is String && _validTrail(value) ? value : null,
      _ => null,
    };

String? _oneOf(Object? value, Set<String> allowed) =>
    value is String && allowed.contains(value) ? value : null;

String? _count(Object? value, {int min = 0, int? max}) {
  if (value is! String || !_countPattern.hasMatch(value)) return null;
  final count = int.tryParse(value);
  return count != null && count >= min && (max == null || count <= max)
      ? value
      : null;
}

bool _validTrail(String value) {
  final entries = value.split('+');
  if (entries.length > 20 || !entries.first.endsWith('-0')) return false;
  return entries.every((entry) {
    final match = _trailEntryPattern.firstMatch(entry);
    return match != null &&
        _trailEventIds.contains(match.group(1)) &&
        _count(match.group(2), max: Duration.millisecondsPerDay) != null;
  });
}
