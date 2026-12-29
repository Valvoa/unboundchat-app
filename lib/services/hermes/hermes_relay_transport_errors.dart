// SPDX-License-Identifier: MIT
part of 'hermes_relay_client.dart';

/// Broad transport outcome. Submit handling further narrows this with [code].
enum HermesRelayTransportFailure {
  unauthenticated,
  timedOut,
  networkUnavailable,
  remoteRejected,
}

/// Bounded relay error codes that are safe to use in local control flow.
enum HermesRelayErrorCode {
  topologyChanged,
  conversationDeleted,
  conversationNotFound,
  revisionConflict,
  conversationQuotaExceeded,
  conversationIdentityQuotaExceeded,
  accountDeleting,
  gatewayQuotaExceeded,
  pendingEnrollmentQuotaExceeded,
  channelQuotaExceeded,
  inboundQueueQuotaExceeded,
  idempotencyQuotaExceeded,
  appEventQuotaExceeded,
  undeliveredByteQuotaExceeded,
  deviceRecordQuotaExceeded,
  deviceQuotaExceeded,
  cloudDeviceQuotaExceeded,
  rateLimited,
  temporarilyUnavailable,
  retainedContentUnavailable,
  channelArchived,
  parentArchived,
  channelHasChildren,
  idempotencyConflict,
  messageIdConflict,
  cursorAhead,
  deviceGenerationMismatch,
  invalidAckCursor,
  ackEventNotOwned,
  staleCapabilityProfile,
  capabilityRevisionExhausted,
  replyTargetUnavailable,
  actionIdConflict,
  promptAlreadyAnswered,
  promptUnavailable,
  hermesNotConnected,
  stopOutcomeUnknown,
  invalidPromptOption,

  /// Media refusals, kept for diagnostics only; no control flow reads them.
  mediaAdmissionBusy,
  mediaQuotaExceeded,
}

/// Source-declared stages; no endpoint path or query can enter a receipt.
enum HermesRelayRequestStage {
  unknown,
  authentication,
  protocol,
  topology,
  channels,
  device,
  events,
  submit,

  /// The media upload POST; a hosted write like the send, but not the send.
  upload,
  acknowledge,
  live,
  management,
}

/// Typed relay transport failure with no raw remote response text.
final class HermesRelayTransportException
    with LoggableError
    implements Exception {
  const HermesRelayTransportException(
    this.failure, {
    this.statusCode,
    this.code,
    this.retryAfter,
    this.requestStage = HermesRelayRequestStage.unknown,
    this.socketFault = SocketFaultKind.other,
    this.malformedResponse = false,
  });

  final HermesRelayTransportFailure failure;
  final int? statusCode;
  final HermesRelayErrorCode? code;
  final Duration? retryAfter;
  final HermesRelayRequestStage requestStage;
  final SocketFaultKind socketFault;
  final bool malformedResponse;

  /// A relay count quota. Protocol v3 sends these as 429 without Retry-After,
  /// yet waiting cannot free a slot.
  bool get isCountQuota =>
      _isDeviceCountQuota ||
      code == HermesRelayErrorCode.gatewayQuotaExceeded ||
      code == HermesRelayErrorCode.channelQuotaExceeded;

  bool get _isDeviceCountQuota => switch (code) {
    HermesRelayErrorCode.deviceQuotaExceeded ||
    HermesRelayErrorCode.deviceRecordQuotaExceeded ||
    HermesRelayErrorCode.cloudDeviceQuotaExceeded => true,
    _ => false,
  };

  @override
  String get errorCode {
    if (malformedResponse) return AppErrorCode.providerApiError;
    if (failure == HermesRelayTransportFailure.unauthenticated ||
        statusCode == 401 ||
        statusCode == 403) {
      return AppErrorCode.providerAuthenticationFailed;
    }
    if (failure == HermesRelayTransportFailure.timedOut ||
        socketFault == SocketFaultKind.timeout) {
      return AppErrorCode.providerTimeout;
    }
    if (socketFault == SocketFaultKind.refused) {
      return AppErrorCode.providerServiceUnavailable;
    }
    // The status alone reads as a rate limit and hides the full agent.
    if (_isDeviceCountQuota) return AppErrorCode.hermesDeviceQuotaExceeded;
    if (statusCode == 429) return AppErrorCode.providerRateLimited;
    if (statusCode != null && statusCode! >= 500) {
      return AppErrorCode.providerServiceUnavailable;
    }
    return failure == HermesRelayTransportFailure.networkUnavailable
        ? AppErrorCode.providerNetworkError
        : AppErrorCode.providerApiError;
  }

  @override
  Map<String, LogValue> get fields => {
    'errorCode': LogValue.errorCode(errorCode),
    'requestStage': LogValue.name(requestStage),
    'failureClass': LogValue.token(
      malformedResponse
          ? 'protocol'
          : failure == HermesRelayTransportFailure.unauthenticated ||
                statusCode == 401 ||
                statusCode == 403
          ? 'authorization'
          : isCountQuota
          ? 'quota'
          : statusCode == 429 || statusCode == 503
          ? 'throttled'
          : failure == HermesRelayTransportFailure.timedOut ||
                socketFault == SocketFaultKind.timeout
          ? 'deadline'
          : failure == HermesRelayTransportFailure.networkUnavailable
          ? 'reachability'
          : 'remote_rejection',
    ),
    'httpStatus': LogValue.count(statusCode ?? 0),
    'relayCode': LogValue.token(code == null ? 'none' : enumToken(code!.name)),
    'socketFault': LogValue.name(socketFault),
    'lifecycleState': LogValue.token('unknown'),
  };

  @override
  String toString() => 'HermesRelayTransportException($errorCode)';
}

HermesRelayRequestStage _relayRequestStage(Uri uri) {
  final parts = uri.pathSegments;
  return switch (parts.isEmpty ? '' : parts.last) {
    'protocol' => HermesRelayRequestStage.protocol,
    'gateways' => HermesRelayRequestStage.topology,
    'channels' => HermesRelayRequestStage.channels,
    'events' => HermesRelayRequestStage.events,
    'messages' => HermesRelayRequestStage.submit,
    'ack' => HermesRelayRequestStage.acknowledge,
    'live' => HermesRelayRequestStage.live,
    _ when parts.contains('devices') => HermesRelayRequestStage.device,
    _ => HermesRelayRequestStage.management,
  };
}

HermesRelayErrorCode? _parseHermesRelayErrorCode(Object? responseData) {
  if (responseData is! Map) return null;
  final raw = responseData['error'];
  if (raw is! String || raw.length > 64) return null;
  return switch (raw) {
    'topology_changed' => HermesRelayErrorCode.topologyChanged,
    'conversation_deleted' => HermesRelayErrorCode.conversationDeleted,
    'conversation_not_found' => HermesRelayErrorCode.conversationNotFound,
    'revision_conflict' => HermesRelayErrorCode.revisionConflict,
    'conversation_quota_exceeded' =>
      HermesRelayErrorCode.conversationQuotaExceeded,
    'conversation_identity_quota_exceeded' =>
      HermesRelayErrorCode.conversationIdentityQuotaExceeded,
    'account_deleting' ||
    'account_deleted' => HermesRelayErrorCode.accountDeleting,
    'gateway_quota_exceeded' => HermesRelayErrorCode.gatewayQuotaExceeded,
    'pending_enrollment_quota_exceeded' =>
      HermesRelayErrorCode.pendingEnrollmentQuotaExceeded,
    'channel_quota_exceeded' => HermesRelayErrorCode.channelQuotaExceeded,
    'inbound_queue_quota_exceeded' =>
      HermesRelayErrorCode.inboundQueueQuotaExceeded,
    'idempotency_quota_exceeded' =>
      HermesRelayErrorCode.idempotencyQuotaExceeded,
    'app_event_quota_exceeded' => HermesRelayErrorCode.appEventQuotaExceeded,
    'undelivered_byte_quota_exceeded' =>
      HermesRelayErrorCode.undeliveredByteQuotaExceeded,
    'device_record_quota_exceeded' =>
      HermesRelayErrorCode.deviceRecordQuotaExceeded,
    'device_quota_exceeded' => HermesRelayErrorCode.deviceQuotaExceeded,
    'cloud_device_quota_exceeded' =>
      HermesRelayErrorCode.cloudDeviceQuotaExceeded,
    'rate_limited' => HermesRelayErrorCode.rateLimited,
    'temporarily_unavailable' => HermesRelayErrorCode.temporarilyUnavailable,
    'retained_content_unavailable' =>
      HermesRelayErrorCode.retainedContentUnavailable,
    'channel_archived' => HermesRelayErrorCode.channelArchived,
    'parent_archived' => HermesRelayErrorCode.parentArchived,
    'channel_has_children' => HermesRelayErrorCode.channelHasChildren,
    'idempotency_conflict' => HermesRelayErrorCode.idempotencyConflict,
    'message_id_conflict' => HermesRelayErrorCode.messageIdConflict,
    'cursor_ahead' => HermesRelayErrorCode.cursorAhead,
    'device_generation_mismatch' =>
      HermesRelayErrorCode.deviceGenerationMismatch,
    'invalid_ack_cursor' => HermesRelayErrorCode.invalidAckCursor,
    'ack_event_not_owned' => HermesRelayErrorCode.ackEventNotOwned,
    'stale_capability_profile' => HermesRelayErrorCode.staleCapabilityProfile,
    'capability_revision_exhausted' =>
      HermesRelayErrorCode.capabilityRevisionExhausted,
    'reply_target_unavailable' => HermesRelayErrorCode.replyTargetUnavailable,
    'action_id_conflict' => HermesRelayErrorCode.actionIdConflict,
    'prompt_already_answered' => HermesRelayErrorCode.promptAlreadyAnswered,
    'prompt_unavailable' => HermesRelayErrorCode.promptUnavailable,
    'hermes_not_connected' => HermesRelayErrorCode.hermesNotConnected,
    'stop_outcome_unknown' => HermesRelayErrorCode.stopOutcomeUnknown,
    'invalid_prompt_option' => HermesRelayErrorCode.invalidPromptOption,
    'media_admission_busy' => HermesRelayErrorCode.mediaAdmissionBusy,
    'media_quota_exceeded' => HermesRelayErrorCode.mediaQuotaExceeded,
    _ => null,
  };
}

Duration? _parseHermesRetryAfter(String? value, {required DateTime now}) {
  if (value == null) return null;
  final trimmed = value.trim();
  final seconds = int.tryParse(trimmed);
  if (seconds != null) return _boundedRetryAfter(Duration(seconds: seconds));

  final match = RegExp(
    r'^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\d{2}) '
    r'(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) '
    r'(\d{4}) (\d{2}):(\d{2}):(\d{2}) GMT$',
  ).firstMatch(trimmed);
  if (match == null) return null;
  const months = {
    'Jan': 1,
    'Feb': 2,
    'Mar': 3,
    'Apr': 4,
    'May': 5,
    'Jun': 6,
    'Jul': 7,
    'Aug': 8,
    'Sep': 9,
    'Oct': 10,
    'Nov': 11,
    'Dec': 12,
  };
  final day = int.parse(match.group(1)!);
  final month = months[match.group(2)!]!;
  final year = int.parse(match.group(3)!);
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  final second = int.parse(match.group(6)!);
  final target = DateTime.utc(year, month, day, hour, minute, second);
  if (target.year != year ||
      target.month != month ||
      target.day != day ||
      target.hour != hour ||
      target.minute != minute ||
      target.second != second) {
    return null;
  }
  return _boundedRetryAfter(target.difference(now.toUtc()));
}

Duration? _boundedRetryAfter(Duration duration) {
  if (duration < const Duration(seconds: 1) ||
      duration > const Duration(hours: 1)) {
    return null;
  }
  return duration;
}
