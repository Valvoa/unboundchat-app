// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../cost/cost_reservation_ledger.dart';
import '../background/background_streaming_service.dart';
import '../privacy/ai_transfer_client_admission.dart';
import '../privacy/privacy_settings_provider.dart';

final agentRunLifecycleRegistryProvider = Provider<AgentRunLifecycleRegistry>(
  (_) => AgentRunLifecycleRegistry(),
);

/// Defines metadata keys and status values shared by agent run lifecycle flows.
class AgentRunLifecycle {
  const AgentRunLifecycle._();

  static const statusReason = 'statusReason';
  static const recoverable = 'recoverable';
  static const safeMessage = 'safeMessage';
  static const parentRunSyncId = 'parentRunSyncId';
  static const continuationKind = 'continuationKind';
  static const continuationSummary = 'continuationSummary';
  static const refinementSummary = 'refinementSummary';
  static const continuationTextByteCount = 'continuationTextByteCount';

  static const cancelling = 'cancelling';
  static const waitingForFeedback = 'waiting_for_feedback';
  static const browserRecoveryPending = 'browser_recovery_pending';
  static const cancelled = 'cancelled';
  static const permissionWaitExpired = 'permission_wait_expired';
  static const completed = 'completed';
  static const failed = 'failed';
  static const interrupted = 'interrupted';
  static const continuationKindContinue = 'continue';
  static const continuationKindRefine = 'refine';
  static const continuationKindRetry = 'retry';

  static const interruptedSafeMessage = 'Interrupted when the app stopped';
  static const cancelledSafeMessage = 'Agent run cancelled.';
}

/// What happened to feedback offered to a run's feedback pause.
enum AgentFeedbackSubmission {
  /// The feedback answered the armed pause.
  accepted,

  /// This pause already has its answer, so the run is resuming.
  alreadySubmitted,

  /// No pause can take it: none is armed yet, or the run has stopped.
  notWaiting,
}

/// Tracks active in-memory agent runs by database ID and sync ID.
class AgentRunLifecycleRegistry {
  final _bySyncId = <String, AgentRunLifecycleEntry>{};
  final _byId = <int, AgentRunLifecycleEntry>{};

  AgentRunLifecycleEntry register({
    required int runId,
    required String syncId,
    required AgentRunCancellationToken token,
    required Future<void> completion,
    Future<void> Function()? cleanup,
  }) {
    final entry = AgentRunLifecycleEntry._(
      runId: runId,
      syncId: syncId,
      token: token,
      completion: completion,
      cleanup: cleanup,
    );
    _bySyncId[syncId] = entry;
    _byId[runId] = entry;
    return entry;
  }

  AgentRunLifecycleEntry? bySyncId(String syncId) => _bySyncId[syncId];

  AgentRunLifecycleEntry? byRunId(int runId) => _byId[runId];

  bool isActive(String syncId) => _bySyncId.containsKey(syncId);

  Future<void>? completionFor(String syncId) => _bySyncId[syncId]?.completion;

  /// Stable snapshot used to cancel and await all runs at a data-partition
  /// boundary without exposing the mutable registry maps.
  List<AgentRunLifecycleEntry> get activeEntries =>
      List<AgentRunLifecycleEntry>.unmodifiable(_bySyncId.values);

  Future<void> unregister(AgentRunLifecycleEntry entry) async {
    if (_bySyncId[entry.syncId] != entry || _byId[entry.runId] != entry) {
      return;
    }
    _bySyncId.remove(entry.syncId);
    _byId.remove(entry.runId);
    await entry.token.dispose();
    await entry.cleanup?.call();
  }
}

/// Holds the cancellation, completion, and cleanup handles for an active run.
class AgentRunLifecycleEntry {
  AgentRunLifecycleEntry._({
    required this.runId,
    required this.syncId,
    required this.token,
    required this.completion,
    required this.cleanup,
  });

  final int runId;
  final String syncId;
  final AgentRunCancellationToken token;
  final Future<void> completion;
  final Future<void> Function()? cleanup;
}

/// The tool-iteration budget shared by a root run and all its descendants.
/// Children debit the same ledger, so delegation cannot multiply the cap.
class AgentIterationAllowance {
  AgentIterationAllowance(int remaining)
    : _remaining = remaining < 0 ? 0 : remaining;

  int _remaining;

  int get remaining => _remaining;

  /// Spends one iteration, refusing when the family budget is exhausted.
  bool tryDebit() {
    if (_remaining <= 0) return false;
    _remaining -= 1;
    return true;
  }

  /// Adds capacity when [AgentRunCancellationToken.extendIterations] is called.
  void extend(int extra) {
    if (extra > 0) _remaining += extra;
  }
}

/// Coordinates cancellation, feedback pauses, and in-flight steps for one run.
class AgentRunCancellationToken {
  AgentRunCancellationToken({
    required this.runId,
    required this.syncId,
    int? initialMaxToolIterations,
    bool zdrEnabled = false,
    PrivacyPolicyRequest? privacyPolicy,
    this.localDataIdentity,
    AiTransferConsentOperation? transferOperation,
    this.admissionBarrier,
    this.accountWriteAllowed,
    this.backgroundLease,
    this.acquireBackgroundLease,
    AgentIterationAllowance? iterationAllowance,
    GenerationAdmissionReservation? budgetAdmissionReservation,
  }) : iterationAllowance =
           iterationAllowance ??
           AgentIterationAllowance(initialMaxToolIterations ?? 0),
       _initialMaxToolIterations = initialMaxToolIterations,
       _legacyZdrEnabled = zdrEnabled,
       _transferOperation = transferOperation,
       _transferBound = transferOperation != null,
       _budgetAdmissionReservation = budgetAdmissionReservation {
    if (privacyPolicy != null) bindPrivacyPolicy(privacyPolicy);
  }

  final int runId;
  final String syncId;
  int _delegatedChildren = 0;
  static const maxDelegatedChildren = 50;

  /// Synchronous reservation shared by concurrent batches of this parent.
  /// This resource count is independent of each child's paid-call admission.
  bool reserveDelegatedChildren(int requested) {
    throwIfCancelled();
    if (requested < 0 ||
        requested > maxDelegatedChildren - _delegatedChildren) {
      return false;
    }
    _delegatedChildren += requested;
    return true;
  }

  int get delegatedChildrenAdmitted => _delegatedChildren;
  final bool _legacyZdrEnabled;
  PrivacyPolicyRequest? _privacyPolicy;

  /// The exact saved policy survives child and review inheritance.
  PrivacyPolicyRequest? get privacyPolicy => _privacyPolicy;
  bool get zdrEnabled => _privacyPolicy?.zdrEnabled ?? _legacyZdrEnabled;

  /// Installs captured authority once, before any provider or budget activity.
  void bindPrivacyPolicy(PrivacyPolicyRequest policy) {
    throwIfCancelled();
    if (_privacyPolicy != null ||
        _activityStarted ||
        _budgetAdmissionReservation != null ||
        localDataIdentity != policy.identity ||
        syncId.isEmpty ||
        !accountWritesAllowed) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    policy.requireCurrent();
    _privacyPolicy = policy;
  }

  /// Privacy fences new content; account cleanup keeps its independent owner.
  bool get requestIsCurrent =>
      !isCancelled &&
      accountWritesAllowed &&
      (_privacyPolicy?.isCurrent ?? admissionBarrier == null) &&
      (_transferOperation == null ||
          (localDataIdentity != null &&
              _transferOperation!.isCurrentFor(localDataIdentity!)));

  void requirePrivacyCurrent() {
    throwIfCancelled();
    if (!requestIsCurrent) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
  }

  BackgroundStreamingLease? backgroundLease;
  final Future<BackgroundStreamingLease?> Function()? acquireBackgroundLease;
  Future<void>? _backgroundResume;
  int _backgroundApprovalWaits = 0;

  /// A permission wait keeps the same isolate until its existing deadline.
  Future<void> beginBackgroundApprovalWait() async {
    _backgroundApprovalWaits++;
    await backgroundLease?.setWaitingForApproval(true);
  }

  Future<void> endBackgroundApprovalWait() async {
    if (_backgroundApprovalWaits == 0) return;
    _backgroundApprovalWaits--;
    if (_backgroundApprovalWaits == 0) {
      await backgroundLease?.setWaitingForApproval(false);
    }
  }

  /// Releases streaming protection when the live turn stops.
  Future<void> releaseBackgroundLease() async {
    final lease = backgroundLease;
    await lease?.release(showCompletionNotification: false);
    if (identical(backgroundLease, lease)) backgroundLease = null;
  }

  /// Concurrent resumes share one acquisition; late acquisitions are released.
  Future<void> resumeBackgroundLease() =>
      _backgroundResume ??= _resumeBackgroundLease().whenComplete(() {
        _backgroundResume = null;
      });

  Future<void> _resumeBackgroundLease() async {
    throwIfCancelled();
    if (backgroundLease != null) return;
    final lease = await acquireBackgroundLease?.call();
    if (isCancelled || !accountWritesAllowed) {
      await lease?.release(showCompletionNotification: false);
      throw const AgentRunCancelledException();
    }
    backgroundLease = lease;
  }

  final int? _initialMaxToolIterations;
  int? extendedMaxToolIterations;
  final LocalDataIdentity? localDataIdentity;
  AiTransferConsentOperation? _transferOperation;
  bool _transferBound;
  bool _activityStarted = false;

  AiTransferConsentOperation? get transferOperation {
    _activityStarted = true;
    return _transferOperation;
  }

  /// Parked startup registers this token before resolving a provider. Its
  /// captured transfer lifetime may be installed once, before any dispatch.
  void bindTransferOperation(AiTransferConsentOperation operation) {
    throwIfCancelled();
    final identity = localDataIdentity;
    if (_transferBound ||
        _activityStarted ||
        _budgetAdmissionReservation != null ||
        identity == null ||
        syncId.isEmpty ||
        !operation.isCurrentFor(identity)) {
      throw StateError('Transfer operation binding is unavailable');
    }
    _transferOperation = operation;
    _transferBound = true;
  }

  final LocalDataWorkAdmissionBarrier? admissionBarrier;

  /// Provider-lifetime check evaluated with this token's captured identity.
  final bool Function(LocalDataIdentity? identity)? accountWriteAllowed;

  /// Uses the existing captured identity, independent of user cancellation.
  bool get accountWritesAllowed =>
      accountWriteAllowed?.call(localDataIdentity) ?? true;
  final AgentIterationAllowance iterationAllowance;
  GenerationAdmissionReservation? _budgetAdmissionReservation;
  final _cancelled = Completer<void>();
  final _feedbackRequests = StreamController<void>.broadcast();
  Completer<String>? _feedbackCompleter;
  // Outlives [takeFeedback] clearing the completer, so a late repeat for the
  // same pause reads as a duplicate rather than a missing pause.
  bool _feedbackPauseAnswered = false;

  StreamSubscription<dynamic>? streamSubscription;

  // Every orchestrator/capability step currently executing. During a parallel
  // tool batch multiple capability steps are in flight at once, so a single
  // scalar cannot represent them all; on cancel we must fail every one. The
  // scalar [currentStepId] is kept working for existing readers (it tracks the
  // most recently started step), but the set is the source of truth for "what
  // is still running".
  final Set<int> _inFlightStepIds = <int>{};
  int? _currentStepId;

  /// The most recently started in-flight step, or null. Assigning a non-null
  /// value also enrolls it in [inFlightStepIds]; assigning null only detaches
  /// the scalar (use [finishStep] to also remove it from the set).
  int? get currentStepId => _currentStepId;
  set currentStepId(int? value) {
    _currentStepId = value;
    if (value != null) {
      _inFlightStepIds.add(value);
    }
  }

  /// Read-only snapshot of every step still in flight.
  Set<int> get inFlightStepIds => Set.unmodifiable(_inFlightStepIds);

  /// Marks [stepId] as no longer in flight and clears [currentStepId] if it was
  /// pointing at it. Call from onStepFinished and step-cleanup blocks so the
  /// in-flight set never leaks completed steps.
  void finishStep(int stepId) {
    _inFlightStepIds.remove(stepId);
    if (_currentStepId == stepId) {
      _currentStepId = null;
    }
  }

  bool get isCancelled => _cancelled.isCompleted;

  GenerationAdmissionReservation? get budgetAdmissionReservation {
    _activityStarted = true;
    final reservation = _budgetAdmissionReservation;
    if (reservation != null && !reservation.isActive) {
      _budgetAdmissionReservation = null;
      return null;
    }
    return reservation;
  }

  void replaceBudgetAdmissionReservation(
    GenerationAdmissionReservation reservation,
  ) {
    if (!accountWritesAllowed) return;
    _activityStarted = true;
    _budgetAdmissionReservation?.release();
    _budgetAdmissionReservation = reservation;
  }

  bool get isFeedbackPauseRequested =>
      _feedbackCompleter != null && !_feedbackCompleter!.isCompleted;

  /// Raises this run's tool-iteration ceiling without restarting the run.
  void extendIterations(int extra) {
    if (extra <= 0 || !accountWritesAllowed) return;
    iterationAllowance.extend(extra);
    extendedMaxToolIterations =
        (extendedMaxToolIterations ?? _initialMaxToolIterations ?? 0) + extra;
  }

  Future<void> get cancelled => _cancelled.future;
  Future<void> get nextFeedbackRequest => _feedbackRequests.stream.first;

  void cancel() {
    if (!_cancelled.isCompleted) {
      _cancelled.complete();
    }
    final feedback = _feedbackCompleter;
    if (feedback != null && !feedback.isCompleted) {
      feedback.completeError(const AgentRunCancelledException());
    }
  }

  Future<void> cancelSubscription() async {
    await streamSubscription?.cancel();
  }

  void throwIfCancelled() {
    if (isCancelled || !accountWritesAllowed) {
      throw const AgentRunCancelledException();
    }
  }

  void throwIfFeedbackPauseRequested() {
    if (isFeedbackPauseRequested) {
      throw const AgentRunFeedbackPauseException();
    }
  }

  bool requestFeedbackPause() {
    if (isCancelled || !accountWritesAllowed) return false;
    if (_feedbackCompleter == null) {
      // A pause is armed before it is published and awaited, so cancellation
      // can fail it first; [takeFeedback] still receives that error.
      _feedbackCompleter = Completer<String>()..future.ignore();
      _feedbackPauseAnswered = false;
    }
    if (!_feedbackRequests.isClosed) {
      _feedbackRequests.add(null);
    }
    return true;
  }

  /// Drops a pause whose setup failed before anything waited on it, so the
  /// failure is not reported as a feedback pause.
  void withdrawFeedbackPause() {
    _feedbackCompleter = null;
    _feedbackPauseAnswered = false;
  }

  AgentFeedbackSubmission submitFeedback(String feedback) {
    if (!accountWritesAllowed) return AgentFeedbackSubmission.notWaiting;
    final completer = _feedbackCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete(feedback);
      _feedbackPauseAnswered = true;
      return AgentFeedbackSubmission.accepted;
    }
    // Cancellation also completes the pause; that is not an answer.
    return _feedbackPauseAnswered && !isCancelled
        ? AgentFeedbackSubmission.alreadySubmitted
        : AgentFeedbackSubmission.notWaiting;
  }

  Future<String> takeFeedback() async {
    final completer = _feedbackCompleter;
    if (completer == null) return '';
    try {
      return await completer.future;
    } finally {
      if (_feedbackCompleter == completer) {
        _feedbackCompleter = null;
      }
    }
  }

  Future<void> dispose() async {
    cancel();
    await releaseBackgroundLease();
    if (accountWritesAllowed) _budgetAdmissionReservation?.release();
    _budgetAdmissionReservation = null;
    if (!_feedbackRequests.isClosed) {
      await _feedbackRequests.close();
    }
  }
}

/// Signals cooperative cancellation of an executing agent run.
class AgentRunCancelledException with LoggableError implements Exception {
  const AgentRunCancelledException();

  @override
  String get errorCode => AppErrorCode.agentRunCancelled;
}

/// Signals that an agent run paused while awaiting user feedback.
class AgentRunFeedbackPauseException with LoggableError implements Exception {
  const AgentRunFeedbackPauseException();

  @override
  String get errorCode => AppErrorCode.agentRunFeedbackPaused;
}
