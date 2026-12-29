// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';

/// Whether Hermes setup can use the current account and local partition.
enum HermesManagementAccess {
  unconfigured,
  backendUnavailable,
  signedOut,
  partitionPreparing,
  partitionBlocked,
  departureFenced,
  accountDeleting,
  offline,
  ready,
}

/// Where the visible Hermes topology came from.
enum HermesTopologyFreshness { none, coldLocal, freshRemote, lastKnownRemote }

/// Bounded outcomes returned to presentation code.
enum HermesManagementOutcome {
  applied,
  appliedRefreshPending,
  alreadyAbsent,
  unknown,
  rejected,
  blocked,
  busy,
}

/// Bounded problems returned to presentation code.
enum HermesManagementProblem {
  unauthenticated,
  notFound,
  invalidInput,
  invalidResponse,
  gatewayQuota,
  pendingCodeQuota,
  channelQuota,
  rateLimited,
  temporarilyUnavailable,
  accountDeleting,
  recoveryBlocked,
  timedOut,
  networkUnavailable,
  parentArchived,
  channelHasChildren,
  remoteRejected,
}

/// The user action currently in progress.
enum HermesManagementOperation {
  refresh,
  issueEnrollmentCode,
  createChannel,
  renameChannel,
  archiveChannel,
  restoreChannel,
  deleteChannel,
  revokeGateway,
}

/// Known local lifecycle state for a cached gateway.
enum HermesManagementGatewayAvailability { unknown, available, unavailable }

/// Known local lifecycle state for a cached channel.
enum HermesManagementChannelAvailability {
  unknown,
  available,
  archived,
  missing,
}

/// Stable target identity for an in-progress operation or result.
@immutable
final class HermesManagementTarget {
  const HermesManagementTarget({
    required this.gatewayId,
    this.channelId,
    this.requestedDisplayName,
    this.requestedArchived,
  });

  final String gatewayId;
  final String? channelId;
  final String? requestedDisplayName;
  final bool? requestedArchived;
}

/// One channel shown by the Hermes management screen.
@immutable
final class HermesManagementChannelRow {
  const HermesManagementChannelRow({
    required this.gatewayId,
    required this.channelId,
    required this.displayName,
    required this.availability,
    required this.archived,
    required this.home,
    required this.serverCreatedAt,
    required this.localConversationId,
  });

  final String gatewayId;
  final String channelId;
  final String displayName;
  final HermesManagementChannelAvailability availability;

  /// Null when a cold cache cannot prove the remote value.
  final bool? archived;

  /// Retained wire metadata. The current UI must not present this as a
  /// scheduling or default-channel promise.
  final bool? home;

  /// Server time, or null for a cold local cache.
  final DateTime? serverCreatedAt;
  final int? localConversationId;
}

/// One gateway and its complete visible channel list.
@immutable
final class HermesManagementGatewayRow {
  HermesManagementGatewayRow({
    required this.gatewayId,
    required this.availability,
    required this.connected,
    required this.serverCreatedAt,
    required this.recoveryBlocked,
    required List<HermesManagementChannelRow> channels,
  }) : channels = List.unmodifiable(channels);

  final String gatewayId;
  final HermesManagementGatewayAvailability availability;

  /// Point-in-time remote observation, or null for a cold local cache.
  final bool? connected;

  /// Server time, or null for a cold local cache.
  final DateTime? serverCreatedAt;
  final bool recoveryBlocked;
  final List<HermesManagementChannelRow> channels;
}

enum HermesEnrollmentStatus {
  none,
  active,
  expired,
  issuanceUnknown,

  /// A fresh, complete read lists a gateway that was not there at issuance,
  /// but it has not reported a connection yet (Hermes still needs a restart).
  enrolled,

  /// A gateway new since issuance reported `connected` in a fresh read.
  connected,
}

/// RAM-only enrollment state.
@immutable
final class HermesEnrollmentState {
  const HermesEnrollmentState._({
    required this.status,
    this.code,
    this.expiresAt,
  });

  const HermesEnrollmentState.none()
    : this._(status: HermesEnrollmentStatus.none);

  const HermesEnrollmentState.active({
    required String code,
    required DateTime expiresAt,
  }) : this._(
         status: HermesEnrollmentStatus.active,
         code: code,
         expiresAt: expiresAt,
       );

  const HermesEnrollmentState.expired({required DateTime expiresAt})
    : this._(status: HermesEnrollmentStatus.expired, expiresAt: expiresAt);

  const HermesEnrollmentState.issuanceUnknown()
    : this._(status: HermesEnrollmentStatus.issuanceUnknown);

  /// The code is used, so it is no longer kept.
  const HermesEnrollmentState.enrolled()
    : this._(status: HermesEnrollmentStatus.enrolled);

  const HermesEnrollmentState.connected()
    : this._(status: HermesEnrollmentStatus.connected);

  final HermesEnrollmentStatus status;
  final String? code;
  final DateTime? expiresAt;
}

/// A result that never exposes a service exception or remote response body.
@immutable
final class HermesManagementResult {
  const HermesManagementResult({
    required this.outcome,
    required this.operation,
    this.target,
    this.problem,
    this.retryAfter,
  });

  final HermesManagementOutcome outcome;
  final HermesManagementOperation operation;
  final HermesManagementTarget? target;
  final HermesManagementProblem? problem;
  final Duration? retryAfter;
}

/// Immutable controller state consumed by the later setup UI.
@immutable
final class HermesManagementState {
  HermesManagementState({
    required this.access,
    required this.freshness,
    required List<HermesManagementGatewayRow> gateways,
    required this.activeOperation,
    required this.activeTarget,
    required this.enrollment,
    required this.lastResult,
    required this.lastSuccessfulRemoteObservationTime,
    this.checkingRemoteStatus = false,
    this.hasConfirmedEmptyGatewayList = false,
  }) : gateways = List.unmodifiable(gateways);

  final HermesManagementAccess access;
  final HermesTopologyFreshness freshness;
  final List<HermesManagementGatewayRow> gateways;
  final HermesManagementOperation? activeOperation;
  final HermesManagementTarget? activeTarget;
  final HermesEnrollmentState enrollment;
  final HermesManagementResult? lastResult;
  final DateTime? lastSuccessfulRemoteObservationTime;

  /// A current complete management read reported zero gateways to the app.
  final bool hasConfirmedEmptyGatewayList;

  /// Cold rows are shown while a remote status probe is still in flight, so
  /// their unknown connection is pending rather than genuinely unknown.
  final bool checkingRemoteStatus;
}
