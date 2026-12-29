// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_event.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Closed telemetry vocabulary: no wire value or exception text is a field.
enum AddAutoOperation {
  negotiate,
  discover,
  publish,
  ticket,
  chain,
  proof,
  authorize,
  plan,
  commit,
  read,
  notice,
  cancel,
  cleanup,
  install,
}

enum AddAutoSide { owner, joiner, survivor }

enum AddAutoPhase {
  refusalVerified,
  refusalUnverified,
  configured,
  recovery,
  selected,
  saved,
  httpWait,
  pending,
  verified,
  eventPending,
  eventDeferred,
  eventReplay,
  eventOk,
  rejected,
  discovery,
  chain,
  proof,
  approval,
  commit,
  uiTerminal,
  terminalObserved,
}

enum AddAutoFailure {
  invalidShape(AppErrorCode.addAutoInvalidShape),
  invalidEncoding(AppErrorCode.addAutoInvalidEncoding),
  limitExceeded(AppErrorCode.addAutoLimitExceeded),
  unsupportedVersion(AppErrorCode.addAutoUnsupportedVersion),
  quotaExceeded(AppErrorCode.addAutoQuotaExceeded),
  locatorCapacity(AppErrorCode.addAutoLocatorCapacity),
  idempotencyConflict(AppErrorCode.addAutoIdempotencyConflict),
  packetOutcomeExists(AppErrorCode.addAutoPacketOutcomeExists),
  outcomeUnknown(AppErrorCode.outcomeUnknown),
  receiptMismatch(AppErrorCode.addAutoReceiptMismatch),
  temporarilyUnavailable(AppErrorCode.addAutoTemporarilyUnavailable),
  invalidProof(AppErrorCode.addAutoInvalidProof),
  pairUsed(AppErrorCode.addAutoPairUsed),
  intentInvalidated(AppErrorCode.addAutoIntentInvalidated),
  localStoreFailed(AppErrorCode.addAutoLocalStoreFailed),
  userCancelled(AppErrorCode.addAutoUserCancelled),
  pairExpired(AppErrorCode.addAutoPairExpired),
  staleEpoch(AppErrorCode.addAutoStaleEpoch),
  upgradeRequired(AppErrorCode.addAutoUpgradeRequired),
  survivorPending(AppErrorCode.addAutoSurvivorPending),
  unavailable(AppErrorCode.addAutoUnavailable),
  requestInFlight(AppErrorCode.addAutoRequestInFlight),
  idleTimeout(AppErrorCode.addAutoIdleTimeout),
  deliveryUnknown(AppErrorCode.addAutoDeliveryUnknown),
  invalidSignature(AppErrorCode.addAutoInvalidSignature),
  scopeMismatch(AppErrorCode.addAutoScopeMismatch),
  localRejected(AppErrorCode.addAutoLocalRejected),
  membershipSuperseded(AppErrorCode.addAutoMembershipSuperseded),
  erasurePending(AppErrorCode.addAutoErasurePending),
  listRollback(AppErrorCode.addAutoListRollback),
  rotationRequired(AppErrorCode.addAutoRotationRequired),
  untrustedSigner(AppErrorCode.addAutoUntrustedSigner),
  notFound(AppErrorCode.addAutoNotFound),
  workBusy(AppErrorCode.addAutoWorkBusy),
  forbidden(AppErrorCode.addAutoForbidden),
  invalidKey(AppErrorCode.addAutoInvalidKey),
  invalidPadding(AppErrorCode.addAutoInvalidPadding),
  commitmentMismatch(AppErrorCode.addAutoCommitmentMismatch),
  sequenceGap(AppErrorCode.addAutoSequenceGap),
  protocolConflict(AppErrorCode.addAutoProtocolConflict),
  unknownOperation(AppErrorCode.addAutoUnknownOperation),
  unsupportedOperation(AppErrorCode.addAutoUnsupportedOperation),
  unauthenticated(AppErrorCode.addAutoUnauthenticated),
  clockSkew(AppErrorCode.clockSkew),
  rateLimited(AppErrorCode.addAutoRateLimited),
  invalidEnvelope(AppErrorCode.addAutoInvalidEnvelope);

  const AddAutoFailure(this.code);
  final String code;
}

int _ordinal = 0;

/// One monotonic timeline spans the app's asynchronous pairing boundaries.
/// The correlation ordinal is local and contains no wire or device identity.
final class AddAutoFlow {
  AddAutoFlow(this.side);
  final AddAutoSide side;
  final int ordinal = ++_ordinal;
  final Stopwatch _watch = Stopwatch()..start();
  AddAutoPhase? _last;

  void phase(AddAutoPhase phase) {
    if (_last != null && _last!.index >= phase.index) return;
    _last = phase;
    AppLogger.instance.event(
      LogEvents.addAutoInstallProgress,
      fields: {
        'operationId': LogValue.count(ordinal),
        'side': LogValue.name(side),
        'mode': LogValue.token('r7'),
        'phase': LogValue.name(phase),
        'durationMs': LogValue.elapsed(_watch.elapsed),
      },
    );
  }
}

/// Startup records the effective creation switch without any binding content.
void addAutoConfiguration(bool enabled) {
  AppLogger.instance.event(
    LogEvents.addAutoNegotiateProgress,
    fields: {
      'phase': LogValue.token('configured'),
      'count': LogValue.count(enabled ? 1 : 0),
    },
  );
}

LogEvent _event(AddAutoOperation op, String outcome) => switch ((op, outcome)) {
  (AddAutoOperation.discover, 'started') => LogEvents.addAutoDiscoverStarted,
  (AddAutoOperation.discover, 'ok') => LogEvents.addAutoDiscoverOk,
  (AddAutoOperation.discover, 'degraded') => LogEvents.addAutoDiscoverDegraded,
  (AddAutoOperation.discover, 'blocked') => LogEvents.addAutoDiscoverBlocked,
  (AddAutoOperation.discover, 'timedOut') => LogEvents.addAutoDiscoverTimedOut,
  (AddAutoOperation.negotiate, 'started') => LogEvents.addAutoNegotiateStarted,
  (AddAutoOperation.negotiate, 'progress') =>
    LogEvents.addAutoNegotiateProgress,
  (AddAutoOperation.negotiate, 'ok') => LogEvents.addAutoNegotiateOk,
  (AddAutoOperation.negotiate, 'degraded') =>
    LogEvents.addAutoNegotiateDegraded,
  (AddAutoOperation.negotiate, 'blocked') => LogEvents.addAutoNegotiateBlocked,
  (AddAutoOperation.negotiate, 'cancelled') =>
    LogEvents.addAutoNegotiateCancelled,
  (AddAutoOperation.negotiate, 'timedOut') =>
    LogEvents.addAutoNegotiateTimedOut,
  (AddAutoOperation.negotiate, 'failed') => LogEvents.addAutoNegotiateFailed,
  (AddAutoOperation.publish, 'started') => LogEvents.addAutoPublishStarted,
  (AddAutoOperation.publish, 'progress') => LogEvents.addAutoPublishProgress,
  (AddAutoOperation.publish, 'ok') => LogEvents.addAutoPublishOk,
  (AddAutoOperation.publish, 'degraded') => LogEvents.addAutoPublishDegraded,
  (AddAutoOperation.publish, 'blocked') => LogEvents.addAutoPublishBlocked,
  (AddAutoOperation.publish, 'cancelled') => LogEvents.addAutoPublishCancelled,
  (AddAutoOperation.publish, 'timedOut') => LogEvents.addAutoPublishTimedOut,
  (AddAutoOperation.publish, 'failed') => LogEvents.addAutoPublishFailed,
  (AddAutoOperation.ticket, 'started') => LogEvents.addAutoTicketStarted,
  (AddAutoOperation.ticket, 'progress') => LogEvents.addAutoTicketProgress,
  (AddAutoOperation.ticket, 'ok') => LogEvents.addAutoTicketOk,
  (AddAutoOperation.ticket, 'degraded') => LogEvents.addAutoTicketDegraded,
  (AddAutoOperation.ticket, 'blocked') => LogEvents.addAutoTicketBlocked,
  (AddAutoOperation.ticket, 'cancelled') => LogEvents.addAutoTicketCancelled,
  (AddAutoOperation.ticket, 'timedOut') => LogEvents.addAutoTicketTimedOut,
  (AddAutoOperation.ticket, 'failed') => LogEvents.addAutoTicketFailed,
  (AddAutoOperation.chain, 'started') => LogEvents.addAutoChainStarted,
  (AddAutoOperation.chain, 'progress') => LogEvents.addAutoChainProgress,
  (AddAutoOperation.chain, 'ok') => LogEvents.addAutoChainOk,
  (AddAutoOperation.chain, 'degraded') => LogEvents.addAutoChainDegraded,
  (AddAutoOperation.chain, 'blocked') => LogEvents.addAutoChainBlocked,
  (AddAutoOperation.chain, 'cancelled') => LogEvents.addAutoChainCancelled,
  (AddAutoOperation.chain, 'timedOut') => LogEvents.addAutoChainTimedOut,
  (AddAutoOperation.chain, 'failed') => LogEvents.addAutoChainFailed,
  (AddAutoOperation.proof, 'started') => LogEvents.addAutoProofStarted,
  (AddAutoOperation.proof, 'progress') => LogEvents.addAutoProofProgress,
  (AddAutoOperation.proof, 'ok') => LogEvents.addAutoProofOk,
  (AddAutoOperation.proof, 'degraded') => LogEvents.addAutoProofDegraded,
  (AddAutoOperation.proof, 'blocked') => LogEvents.addAutoProofBlocked,
  (AddAutoOperation.proof, 'cancelled') => LogEvents.addAutoProofCancelled,
  (AddAutoOperation.proof, 'timedOut') => LogEvents.addAutoProofTimedOut,
  (AddAutoOperation.proof, 'failed') => LogEvents.addAutoProofFailed,
  (AddAutoOperation.authorize, 'started') => LogEvents.addAutoAuthorizeStarted,
  (AddAutoOperation.authorize, 'progress') =>
    LogEvents.addAutoAuthorizeProgress,
  (AddAutoOperation.authorize, 'ok') => LogEvents.addAutoAuthorizeOk,
  (AddAutoOperation.authorize, 'degraded') =>
    LogEvents.addAutoAuthorizeDegraded,
  (AddAutoOperation.authorize, 'blocked') => LogEvents.addAutoAuthorizeBlocked,
  (AddAutoOperation.authorize, 'cancelled') =>
    LogEvents.addAutoAuthorizeCancelled,
  (AddAutoOperation.authorize, 'timedOut') =>
    LogEvents.addAutoAuthorizeTimedOut,
  (AddAutoOperation.authorize, 'failed') => LogEvents.addAutoAuthorizeFailed,
  (AddAutoOperation.plan, 'started') => LogEvents.addAutoPlanStarted,
  (AddAutoOperation.plan, 'progress') => LogEvents.addAutoPlanProgress,
  (AddAutoOperation.plan, 'ok') => LogEvents.addAutoPlanOk,
  (AddAutoOperation.plan, 'degraded') => LogEvents.addAutoPlanDegraded,
  (AddAutoOperation.plan, 'blocked') => LogEvents.addAutoPlanBlocked,
  (AddAutoOperation.plan, 'cancelled') => LogEvents.addAutoPlanCancelled,
  (AddAutoOperation.plan, 'timedOut') => LogEvents.addAutoPlanTimedOut,
  (AddAutoOperation.plan, 'failed') => LogEvents.addAutoPlanFailed,
  (AddAutoOperation.commit, 'started') => LogEvents.addAutoCommitStarted,
  (AddAutoOperation.commit, 'progress') => LogEvents.addAutoCommitProgress,
  (AddAutoOperation.commit, 'ok') => LogEvents.addAutoCommitOk,
  (AddAutoOperation.commit, 'degraded') => LogEvents.addAutoCommitDegraded,
  (AddAutoOperation.commit, 'blocked') => LogEvents.addAutoCommitBlocked,
  (AddAutoOperation.commit, 'cancelled') => LogEvents.addAutoCommitCancelled,
  (AddAutoOperation.commit, 'timedOut') => LogEvents.addAutoCommitTimedOut,
  (AddAutoOperation.commit, 'failed') => LogEvents.addAutoCommitFailed,
  (AddAutoOperation.read, 'started') => LogEvents.addAutoReadStarted,
  (AddAutoOperation.read, 'progress') => LogEvents.addAutoReadProgress,
  (AddAutoOperation.read, 'ok') => LogEvents.addAutoReadOk,
  (AddAutoOperation.read, 'degraded') => LogEvents.addAutoReadDegraded,
  (AddAutoOperation.read, 'blocked') => LogEvents.addAutoReadBlocked,
  (AddAutoOperation.read, 'cancelled') => LogEvents.addAutoReadCancelled,
  (AddAutoOperation.read, 'timedOut') => LogEvents.addAutoReadTimedOut,
  (AddAutoOperation.read, 'failed') => LogEvents.addAutoReadFailed,
  (AddAutoOperation.notice, 'started') => LogEvents.addAutoNoticeStarted,
  (AddAutoOperation.notice, 'progress') => LogEvents.addAutoNoticeProgress,
  (AddAutoOperation.notice, 'ok') => LogEvents.addAutoNoticeOk,
  (AddAutoOperation.notice, 'degraded') => LogEvents.addAutoNoticeDegraded,
  (AddAutoOperation.notice, 'blocked') => LogEvents.addAutoNoticeBlocked,
  (AddAutoOperation.notice, 'cancelled') => LogEvents.addAutoNoticeCancelled,
  (AddAutoOperation.notice, 'timedOut') => LogEvents.addAutoNoticeTimedOut,
  (AddAutoOperation.notice, 'failed') => LogEvents.addAutoNoticeFailed,
  (AddAutoOperation.cancel, 'started') => LogEvents.addAutoCancelStarted,
  (AddAutoOperation.cancel, 'progress') => LogEvents.addAutoCancelProgress,
  (AddAutoOperation.cancel, 'ok') => LogEvents.addAutoCancelOk,
  (AddAutoOperation.cancel, 'degraded') => LogEvents.addAutoCancelDegraded,
  (AddAutoOperation.cancel, 'blocked') => LogEvents.addAutoCancelBlocked,
  (AddAutoOperation.cancel, 'cancelled') => LogEvents.addAutoCancelCancelled,
  (AddAutoOperation.cancel, 'timedOut') => LogEvents.addAutoCancelTimedOut,
  (AddAutoOperation.cancel, 'failed') => LogEvents.addAutoCancelFailed,
  (AddAutoOperation.cleanup, 'started') => LogEvents.addAutoCleanupStarted,
  (AddAutoOperation.cleanup, 'progress') => LogEvents.addAutoCleanupProgress,
  (AddAutoOperation.cleanup, 'ok') => LogEvents.addAutoCleanupOk,
  (AddAutoOperation.cleanup, 'degraded') => LogEvents.addAutoCleanupDegraded,
  (AddAutoOperation.cleanup, 'blocked') => LogEvents.addAutoCleanupBlocked,
  (AddAutoOperation.cleanup, 'cancelled') => LogEvents.addAutoCleanupCancelled,
  (AddAutoOperation.cleanup, 'timedOut') => LogEvents.addAutoCleanupTimedOut,
  (AddAutoOperation.cleanup, 'failed') => LogEvents.addAutoCleanupFailed,
  (AddAutoOperation.install, 'started') => LogEvents.addAutoInstallStarted,
  (AddAutoOperation.install, 'progress') => LogEvents.addAutoInstallProgress,
  (AddAutoOperation.install, 'ok') => LogEvents.addAutoInstallOk,
  (AddAutoOperation.install, 'degraded') => LogEvents.addAutoInstallDegraded,
  (AddAutoOperation.install, 'blocked') => LogEvents.addAutoInstallBlocked,
  (AddAutoOperation.install, 'cancelled') => LogEvents.addAutoInstallCancelled,
  (AddAutoOperation.install, 'timedOut') => LogEvents.addAutoInstallTimedOut,
  (AddAutoOperation.install, 'failed') => LogEvents.addAutoInstallFailed,
  _ => throw ArgumentError('Invalid diagnostic outcome'),
};

/// One diagnostic spans verification and its actual durable commit, even when
/// the encrypted operation becomes known only inside a store transaction.
final class AddAutoTrace {
  AddAutoTrace(
    this.operation,
    this.side, {
    this.phase = AddAutoPhase.saved,
    this.legacy = false,
  }) {
    _emit('started');
  }
  final AddAutoOperation operation;
  final AddAutoSide side;
  final AddAutoPhase phase;
  final bool legacy;
  final int ordinal = ++_ordinal;
  final Stopwatch watch = Stopwatch()..start();
  bool _settled = false;

  void _emit(String outcome, {Object? error, AddAutoFailure? failure}) {
    AppLogger.instance.event(
      _event(
        phase == AddAutoPhase.terminalObserved &&
                {'blocked', 'failed', 'timedOut', 'degraded'}.contains(outcome)
            ? AddAutoOperation.read
            : operation,
        outcome,
      ),
      fields: {
        'operationId': LogValue.count(ordinal),
        'side': LogValue.name(side),
        'mode': LogValue.token(legacy ? 'r6' : 'r7'),
        if (phase == AddAutoPhase.terminalObserved)
          'phase': LogValue.token('terminal_observed')
        else
          'phase': LogValue.name(phase),
        'durationMs': LogValue.elapsed(watch.elapsed),
        if (error != null) 'errorRuntimeType': LogValue.errorType(error),
        if (failure != null) 'errorCode': LogValue.errorCode(failure.code),
      },
    );
  }

  /// Call only after protected storage has acknowledged the complete mutation.
  void finish([Object? result]) {
    if (_settled) return;
    _settled = true;
    if (operation == AddAutoOperation.ticket &&
        (result == 'cancelled' || result == 'expired')) {
      final reason = result == 'cancelled'
          ? AddAutoFailure.userCancelled
          : AddAutoFailure.pairExpired;
      _emit(
        result == 'cancelled' ? 'cancelled' : 'ok',
        error: FormatException(reason.code),
        failure: reason,
      );
      return;
    }
    final refusal = operation == AddAutoOperation.ticket && result == 'refused'
        ? AddAutoFailure.pairUsed
        : operation == AddAutoOperation.install
        ? switch (result) {
            'local_rejected' => AddAutoFailure.localRejected,
            'membership_superseded' => AddAutoFailure.membershipSuperseded,
            _ => null,
          }
        : null;
    if (refusal == null) {
      _emit('ok');
    } else {
      _emit('blocked', error: FormatException(refusal.code), failure: refusal);
    }
  }

  /// Discovery classifications are fixed codes and distinct exported outcomes.
  void discovery(String kind, String? code) {
    if (_settled) return;
    _settled = true;
    final failure = code == null
        ? null
        : AddAutoFailure.values.firstWhere(
            (f) => f.code == code,
            orElse: () => AddAutoFailure.invalidShape,
          );
    final outcome = switch (kind) {
      'available' || 'ticket' => 'ok',
      'empty' ||
      'unsupported' ||
      'invalid_records' ||
      'refused' ||
      'transport_failure' => 'degraded',
      'timeout' || 'deadline' => 'timedOut',
      _ => 'blocked',
    };
    _emit(
      outcome,
      error: failure == null ? null : FormatException(failure.code),
      failure: failure,
    );
  }

  /// Recovery retains reads and cleanup while refusing positive work.
  void degrade(AddAutoFailure failure) {
    if (_settled) return;
    _settled = true;
    _emit('degraded', error: FormatException(failure.code), failure: failure);
  }

  /// Exception text is never retained or exported, including native I/O errors.
  void failed(Object error) {
    if (_settled) return;
    _settled = true;
    final disconnected =
        error is SocketException || error is WebSocketException;
    final failure = error is TimeoutException
        ? AddAutoFailure.outcomeUnknown
        : disconnected
        ? AddAutoFailure.deliveryUnknown
        : error is FormatException
        ? AddAutoFailure.values.firstWhere(
            (f) => f.code == error.message,
            orElse: () => AddAutoFailure.invalidShape,
          )
        : AddAutoFailure.localStoreFailed;
    _emit(
      (phase == AddAutoPhase.refusalVerified ||
                  phase == AddAutoPhase.terminalObserved) &&
              failure == AddAutoFailure.localStoreFailed
          ? 'failed'
          : error is TimeoutException
          ? 'timedOut'
          : disconnected
          ? 'degraded'
          : 'blocked',
      error: error,
      failure: failure,
    );
  }
}

/// Every runtime boundary reports errors once; pure protocol helpers propagate.
Future<T> traceAddAuto<T>(
  AddAutoOperation operation,
  AddAutoSide side,
  Future<T> Function() action, {
  AddAutoPhase phase = AddAutoPhase.saved,
  AddAutoFailure? degradedOutcome,
}) async {
  final trace = AddAutoTrace(operation, side, phase: phase);
  try {
    final value = await action();
    if (degradedOutcome == null) {
      trace.finish(value);
    } else {
      trace.degrade(degradedOutcome);
    }
    return value;
  } on Object catch (error) {
    trace.failed(error);
    rethrow;
  }
}
