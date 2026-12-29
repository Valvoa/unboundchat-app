// SPDX-License-Identifier: MIT
import '../../../cost/cost_reservation_ledger.dart';
import '../../agent_run_lifecycle.dart';
import '../contracts/turn_types.dart';

/// Cell revocation keeps the turn's identity, privacy and budget authority.
/// Run cancellation flows both ways; local cell expiry never flows back up.
class CodeCellCancellationToken extends AgentRunCancellationToken {
  CodeCellCancellationToken(this.parent)
    : super(
        runId: parent.runId,
        syncId: parent.syncId,
        zdrEnabled: parent.zdrEnabled,
        privacyPolicy: parent.privacyPolicy,
        localDataIdentity: parent.localDataIdentity,
        transferOperation: parent.transferOperation,
        admissionBarrier: parent.admissionBarrier,
        accountWriteAllowed: parent.accountWriteAllowed,
        iterationAllowance: parent.iterationAllowance,
      ) {
    parent.cancelled.then((_) => revokeCell());
  }

  final AgentRunCancellationToken parent;
  bool _disposing = false;
  bool _releasedBackground = false;

  /// Dispatchers use cancel to end the run, including expired saved approvals.
  @override
  void cancel() {
    if (!_disposing) parent.cancel();
    revokeCell();
  }

  /// Revokes only this cell's authority before joining its admitted effects.
  void revokeCell() => super.cancel();

  @override
  bool get isCancelled => super.isCancelled || parent.isCancelled;

  @override
  void throwIfCancelled() {
    parent.throwIfCancelled();
    super.throwIfCancelled();
  }

  @override
  bool get isFeedbackPauseRequested =>
      parent.isFeedbackPauseRequested || super.isFeedbackPauseRequested;

  @override
  void throwIfFeedbackPauseRequested() {
    parent.throwIfFeedbackPauseRequested();
    super.throwIfFeedbackPauseRequested();
  }

  @override
  void requirePrivacyCurrent() {
    parent.requirePrivacyCurrent();
    super.requirePrivacyCurrent();
  }

  @override
  bool get requestIsCurrent =>
      parent.requestIsCurrent && super.requestIsCurrent;

  @override
  GenerationAdmissionReservation? get budgetAdmissionReservation =>
      parent.budgetAdmissionReservation;

  @override
  void replaceBudgetAdmissionReservation(
    GenerationAdmissionReservation reservation,
  ) => parent.replaceBudgetAdmissionReservation(reservation);

  @override
  Future<void> releaseBackgroundLease() {
    if (_disposing) return Future<void>.value();
    _releasedBackground = true;
    return parent.releaseBackgroundLease();
  }

  /// An expired permission wait must not leave the continuing turn unprotected.
  Future<void> restoreParentBackgroundLease() async {
    if (_releasedBackground && parent.requestIsCurrent) {
      await parent.resumeBackgroundLease();
    }
  }

  @override
  Future<void> resumeBackgroundLease() {
    throwIfCancelled();
    return parent.resumeBackgroundLease();
  }

  @override
  set currentStepId(int? value) {
    super.currentStepId = value;
    parent.currentStepId = value;
  }

  @override
  void finishStep(int stepId) {
    super.finishStep(stepId);
    parent.finishStep(stepId);
  }

  // The cell does not own the parent's lease or reservation.
  @override
  Future<void> dispose() async {
    _disposing = true;
    revokeCell();
    await cancelSubscription();
    await super.dispose();
  }
}

/// A lazy view preserves every frozen field and replaces only cancellation.
/// This also avoids rebinding the shared run registry during concurrent RPC.
class CodeCellTurnScope implements RuntimeTurnScope {
  CodeCellTurnScope(this.parent, this.token);
  final RuntimeTurnScope parent;
  @override
  final CodeCellCancellationToken token;
  @override
  get run => parent.run;
  @override
  get analytics => parent.analytics;
  @override
  get session => parent.session;
  @override
  get kind => parent.kind;
  @override
  get model => parent.model;
  @override
  get workspace => parent.workspace;
  @override
  get surface => parent.surface;
  @override
  get skillLedger => parent.skillLedger;
  @override
  get skillViews => parent.skillViews;
  @override
  get memoryApplier => parent.memoryApplier;
  @override
  get trustedUrlFetchHosts => parent.trustedUrlFetchHosts;
  @override
  get attended => parent.attended;
  @override
  get skillActor => parent.skillActor;
  @override
  get userRequestedSkillEdit => parent.userRequestedSkillEdit;
  @override
  get privateChat => parent.privateChat;
  @override
  get projectId => parent.projectId;
  @override
  get settings => parent.settings;
  @override
  get learningJobId => parent.learningJobId;
  @override
  get skillRepository => parent.skillRepository;
  @override
  get trace => parent.trace;
}
