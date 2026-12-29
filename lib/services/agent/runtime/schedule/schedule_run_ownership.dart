// SPDX-License-Identifier: MIT
import 'dart:async';
import '../../../../core/storage/owned_file_lock.dart';

import '../../../../core/database/database.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import 'schedule_diagnostics.dart';
import '../../../privacy/ai_transfer_consent.dart';
import '../../../privacy/privacy_settings_provider.dart';
import '../../agent_run_lifecycle.dart';
import '../../code/agent_code_sandbox.dart' show CodeNativeCleanupDebt;
import '../contracts/turn_types.dart';

/// Captured graph authority shared by its scans and occurrence owners.
final class ScheduleRunAuthority {
  const ScheduleRunAuthority({
    required this.identity,
    required this.barrier,
    required this.generation,
    required this.beginTransfer,
    required this.privacyPolicy,
  });
  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier barrier;
  final int generation;
  final AiTransferConsentOperation? Function() beginTransfer;
  final PrivacyPolicySource privacyPolicy;

  void requireCurrent() => barrier.requireGeneration(identity, generation);
  bool get current {
    try {
      requireCurrent();
      return true;
      // log-hygiene: ignore a refused captured graph is reported as an
      // interrupted occurrence by DriftScheduleEngine._fire.
    } on LocalDataWorkAdmissionException {
      return false;
    }
  }
}

/// Owns cancellation through startup, provider work, delivery and cleanup.
final class ScheduledRunOwner {
  ScheduledRunOwner(this.authority) {
    authority.requireCurrent();
    // The owner may settle before any drain caller joins it. Observe the same
    // error without changing the failed completion seen by later joiners.
    unawaited(
      completion.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeCronFireFailed,
            fields: {
              'phase': LogValue.token('owner_cleanup'),
              'errorCode': LogValue.errorCode(scheduleErrorCode(error)),
            },
            error: error,
            stackTrace: stack,
          );
        },
      ),
    );
  }
  final ScheduleRunAuthority authority;
  final _cancelled = Completer<void>();
  final _completion = Completer<void>();
  AgentRunCancellationToken? token;
  PrivacyPolicyRequest? policy;
  final Set<Future<void>> _children = {};
  final Set<_ScheduledReadNativeDebt> _readNativeDebts = {};
  Future<void>? _settling;
  Object? _cleanupError;
  StackTrace? _cleanupStack;
  Future<void> get completion => _completion.future;
  bool get isCancelled => _cancelled.isCompleted || token?.isCancelled == true;

  void requireCurrent() {
    authority.requireCurrent();
    if (isCancelled) throw const AgentRunCancelledException();
    policy?.requireCurrent();
  }

  void cancel() {
    if (!_cancelled.isCompleted) _cancelled.complete();
    token?.cancel();
  }

  AgentRunCancellationToken bind(AgentRun run, {required bool scriptOnly}) {
    requireCurrent();
    final captured = policy;
    if (captured == null) {
      throw StateError('Scheduled privacy policy is missing');
    }
    captured.requireCurrent();
    final value = AgentRunCancellationToken(
      runId: run.id,
      syncId: run.syncId ?? run.id.toString(),
      initialMaxToolIterations: TurnPolicy.scheduled.maxIterations,
      localDataIdentity: authority.identity,
      privacyPolicy: captured,
      admissionBarrier: authority.barrier,
      accountWriteAllowed: (_) => authority.current,
      transferOperation: scriptOnly ? null : authority.beginTransfer(),
    );
    token = value;
    if (_cancelled.isCompleted) value.cancel();
    return value;
  }

  Future<T> read<T>(Future<T> Function() action) async {
    requireCurrent();
    final result = await Future.any<T>([
      Future<T>.sync(action),
      _cancelled.future.then<T>(
        (_) => throw const AgentRunCancelledException(),
      ),
      if (token case final value?)
        value.cancelled.then<T>(
          (_) => throw const AgentRunCancelledException(),
        ),
    ]);
    requireCurrent();
    return result;
  }

  /// Joins actual admitted file work, including its original native cleanup.
  /// Cancellation denies its result; it never races away from a held read.
  Future<T> readJoined<T>(Future<T> Function() action) async {
    requireCurrent();
    if (_settling != null) throw const AgentRunCancelledException();
    final joined = Completer<void>();
    track(joined.future); // Register before invoking action or its first await.
    var nativeDebt = false;
    try {
      final result = await action();
      requireCurrent();
      return result;
    } on CodeNativeCleanupDebt catch (debt) {
      nativeDebt = true;
      final retained = _ScheduledReadNativeDebt(
        debt.owner,
        debt.actualRetirement,
      );
      _readNativeDebts.add(retained);
      unawaited(
        debt.actualRetirement.then<void>(
          (_) {
            _readNativeDebts.remove(retained);
            joined.complete();
          },
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentRuntimeObservationTimedOut
                  : LogEvents.agentRuntimeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'schedule_run_ownership',
                operation: 'read_joined',
                category: 'agent',
              ),
            );

            // Failed native retirement is reported through the registered child's
            // cleanupFailed/settle path. Retain the SAME owner and native future.
            joined.completeError(error, stack);
          },
        ),
      );
      rethrow;
    } finally {
      // The owning await propagates ordinary settled errors. They are not
      // unproved native cleanup and cannot permanently quarantine clean work.
      if (!nativeDebt) joined.complete();
    }
  }

  /// A mutation owns admission only through its publication and transaction.
  Future<T> mutate<T>(Future<T> Function() action) async {
    requireCurrent();
    final lease = authority.barrier.acquire(authority.identity);
    try {
      // Return a published row to the owner even if cancellation arrived
      // during the mutation, so its terminal cleanup retains the row id.
      return await action();
    } finally {
      lease.release();
    }
  }

  /// A scheduled approval refusal cancels the loop token, but still has an
  /// honest blocked ledger outcome to publish under its original graph.
  Future<T> finish<T>(Future<T> Function() action) async {
    authority.requireCurrent();
    if (_cancelled.isCompleted) throw const AgentRunCancelledException();
    final lease = authority.barrier.acquire(authority.identity);
    try {
      return await action();
    } finally {
      lease.release();
    }
  }

  /// Heartbeats started before cancellation must settle before database cutover.
  void track(Future<void> child) {
    _children.add(child);
    unawaited(
      child.then<void>(
        (_) => _children.remove(child),
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'schedule_run_ownership',
              operation: 'track',
              category: 'agent',
            ),
          );

          _children.remove(child);
          cleanupFailed(error, stack);
        },
      ),
    );
  }

  void cleanupFailed(Object error, StackTrace stack) {
    _cleanupError ??= error;
    _cleanupStack ??= stack;
  }

  Future<void> settle() => _settling ??= _settle();

  OwnedFileLock? executionLease;

  Future<void> _settle() async {
    try {
      if (_children.isNotEmpty) await Future.wait(_children.toList());
      await token?.releaseBackgroundLease();
      if (_cleanupError case final error?) {
        Error.throwWithStackTrace(error, _cleanupStack!);
      }
      await executionLease?.close();
      _completion.complete();
    } catch (error, stack) {
      _completion.completeError(error, stack);
      rethrow;
    }
  }
}

/// Strong original native ownership; no retry, authority or native I/O.
final class _ScheduledReadNativeDebt {
  const _ScheduledReadNativeDebt(this.owner, this.actualRetirement);
  final Object owner;
  final Future<void> actualRetirement;
}
