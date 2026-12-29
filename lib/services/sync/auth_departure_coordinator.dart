// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart' show GoTrueClient;

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

typedef AuthDeparturePreparation = Future<void> Function();
typedef AuthDepartureResume = Future<void> Function();
typedef AuthDepartureFence = void Function();
typedef AuthDepartureLocalRelease =
    AuthDepartureLocalReleaseDecision Function();

enum AuthDepartureLocalReleaseDecision {
  releasedRelayOnly('released_relay_only'),
  releasedPreviewRearmed('released_preview_rearmed'),
  releasedNoBridge('released_no_bridge'),
  releasedPreviewDeclined('released_preview_declined'),
  committed('committed'),
  workInFlight('work_in_flight'),
  bindingChanged('binding_changed'),
  retainedIdentityChanged('retained_identity_changed'),
  noRelayRight('no_relay_right'),
  terminalAccount('terminal_account'),
  authorizationRejected('authorization_rejected');

  const AuthDepartureLocalReleaseDecision(this.reason);

  final String reason;
}

final class _AuthDepartureRequestGroup {
  _AuthDepartureRequestGroup(this.scope);

  final Object? scope;
  final previewIdentity = Object();
  AuthDepartureLocalRelease? release;
  bool? Function()? releasePreview;
  bool bindingChanged = false;
  bool preparationFailed = false;
  bool preparationSucceeded = false;
  bool independentlyFenced = false;
}

/// One scoped right to resume after a reversible auth departure.
abstract interface class AuthDepartureResumeHandle {
  Future<void> resume();
}

/// Exclusive lease for one interactive account replacement.
final class AuthAccountReplacementLease {
  AuthAccountReplacementLease._(this._coordinator);

  AuthDepartureCoordinator? _coordinator;

  /// Remains valid across facade reconstruction until root work settles.
  bool get isActive => identical(_coordinator?._activeAuthTransition, this);

  void release() {
    final coordinator = _coordinator;
    if (coordinator == null) return;
    _coordinator = null;
    coordinator._releaseAuthTransition(this);
  }
}

/// Exclusive lease for one deliberate sign-out or account deletion.
final class AuthDepartureLease {
  AuthDepartureLease._(this._coordinator);

  AuthDepartureCoordinator? _coordinator;

  _AuthDepartureRequestGroup? get _group {
    final coordinator = _coordinator;
    return identical(coordinator?._activeAuthTransition, this)
        ? coordinator?._requestGroup
        : null;
  }

  /// Opaque identity shared by the active and queued departure leases.
  Object? get previewGroup => _group?.previewIdentity;

  /// Keep the first attributed preview release for this group.
  void attributePreviewRelease(bool? Function() release) {
    final group = _group;
    if (group != null) group.releasePreview ??= release;
  }

  void release() {
    final coordinator = _coordinator;
    if (coordinator == null) return;
    _coordinator = null;
    coordinator._releaseAuthTransition(this);
  }
}

/// One app-wide gate that must finish before a deliberate auth change.
final class AuthDepartureCoordinator {
  Object? _owner;
  Object? _preparationScope;
  AuthDeparturePreparation? _guard;
  AuthDepartureResume? _resume;
  AuthDepartureFence? _fence;
  AuthDepartureLocalRelease? Function()? _captureLocalRelease;
  _AuthDepartureRequestGroup? _requestGroup;
  int _preparationCount = 0;
  static int _nextReleaseOperationId = 0;
  Future<void>? _preparationInFlight;
  Future<void>? _resumeInFlight;
  Object? _preparedScope;
  _CoordinatorAuthDepartureResumeHandle? _pendingResume;
  int _preparationGeneration = 0;
  Object? _activeAuthTransition;
  final List<Completer<AuthDepartureLease>> _pendingAuthDepartures = [];
  int _authDepartureRequestCount = 0;
  final Set<void Function()> _accountReplacementReleaseListeners = {};
  final _attachmentStops = <Future<void>? Function()>{};

  /// Blocks admission from the first request until the last lease releases.
  bool get isAuthTransitionPending =>
      _authDepartureRequestCount != 0 || isAccountReplacementActive;

  /// Keep an existing attachment owner available to the auth cutover.
  void Function() registerAttachmentStop(Future<void>? Function() stop) {
    _attachmentStops.add(stop);
    if (isAuthTransitionPending) unawaited(stop());
    return () => _attachmentStops.remove(stop);
  }

  Future<void>? _stopAttachmentTransfers() {
    final active = [for (final stop in _attachmentStops.toList()) ?stop()];
    if (active.isEmpty) return null;
    return Future.wait(active).then((_) {});
  }

  /// An interactive sign-in owns this transition and its own partition cutover.
  bool get isAccountReplacementActive =>
      _activeAuthTransition is AuthAccountReplacementLease;

  /// The SDK reports a sign-in candidate before its profile is verified. While
  /// an account replacement is active that identity is unproven and the
  /// replacement switches partitions itself, so a follower must not. When the
  /// lease is released the settled identity is reported once, so a divergence
  /// left by a cancelled or refused replacement is still reconciled.
  Stream<String?> deferDuringAccountReplacement(
    Stream<String?> userIds, {
    required String? Function() currentUserId,
  }) {
    StreamSubscription<String?>? source;
    late final StreamController<String?> output;
    void reconcile() {
      if (output.isClosed) return;
      final userId = currentUserId();
      AppLogger.instance.event(
        LogEvents.storageLocalDataClientObserved,
        fields: {
          'phase': LogValue.token('identity_change_reconciled'),
          'signedIn': LogValue.flag(userId != null),
        },
      );
      output.add(userId);
    }

    output = StreamController<String?>(
      onListen: () {
        _accountReplacementReleaseListeners.add(reconcile);
        source = userIds.listen(
          (userId) {
            if (!isAccountReplacementActive) {
              output.add(userId);
              return;
            }
            AppLogger.instance.event(
              LogEvents.storageLocalDataClientObserved,
              fields: {
                'phase': LogValue.token('identity_change_deferred'),
                'signedIn': LogValue.flag(userId != null),
              },
            );
          },
          onError: output.addError,
          onDone: output.close,
        );
      },
      onCancel: () {
        _accountReplacementReleaseListeners.remove(reconcile);
        // Joining the source's cancellation would re-zone an already settled
        // cancel; the follower's own cancel completes now, failures are logged.
        final cancelling = source?.cancel();
        if (cancelling == null) return;
        unawaited(
          cancelling.catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.storageLocalDataObserverCleanupDegraded,
              error: error,
              stackTrace: stackTrace,
            );
          }),
        );
      },
    );
    return output.stream;
  }

  /// Startup's one follower of [auth] identities for [partition]. Raw repeats
  /// such as token refreshes are dropped before deferral, never after it: the
  /// release reconcile must reach [partition] even when it names the identity
  /// reported before the replacement, which a refused replacement restores.
  void followAuthenticatedIdentity(
    LocalDataPartitionController partition,
    GoTrueClient auth,
  ) {
    partition.observeAuthenticatedUserIds(
      deferDuringAccountReplacement(
        auth.onAuthStateChange
            .map((state) => state.session?.user.id)
            .distinct(),
        currentUserId: () => auth.currentUser?.id,
      ),
    );
  }

  Future<void> bind({
    required Object owner,
    Object? preparationScope,
    required AuthDeparturePreparation prepare,
    AuthDepartureResume? resume,
    AuthDepartureFence? fence,
    AuthDepartureLocalRelease? Function()? captureLocalRelease,
  }) {
    final nextScope = preparationScope ?? owner;
    final previousScope = _preparationScope;
    if (previousScope != null && !identical(previousScope, nextScope)) {
      _preparationGeneration++;
      _preparedScope = null;
      _pendingResume = null;
    }
    _owner = owner;
    _preparationScope = nextScope;
    _guard = prepare;
    _resume = resume;
    _fence = fence;
    _captureLocalRelease = captureLocalRelease;
    _requestGroup?.bindingChanged = true;
    if (_authDepartureRequestCount > 0) fence?.call();
    return _settleBinding(owner, nextScope);
  }

  void unbind(Object owner) {
    if (!identical(_owner, owner)) return;
    // Keep the last scope and guard as the fail-closed fallback while a
    // same-account Riverpod binding is being rebuilt.
    _owner = null;
    _requestGroup?.bindingChanged = true;
  }

  /// Prepare an irreversible departure such as sign-out or account deletion.
  Future<void> prepare([AuthDepartureLease? lease]) {
    final group = lease != null && identical(lease, _activeAuthTransition)
        ? _requestGroup
        : null;
    return _schedulePreparation(group).work;
  }

  /// Prepare an account replacement and return its scope-bound resume right.
  Future<AuthDepartureResumeHandle?> prepareReversible() {
    final request = _schedulePreparation();
    return request.work.then<AuthDepartureResumeHandle?>((_) {
      final scope = request.scope;
      if (scope == null) return null;
      return _CoordinatorAuthDepartureResumeHandle(
        this,
        scope: scope,
        generation: request.generation,
      );
    });
  }

  _AuthDeparturePreparationRequest _schedulePreparation([
    _AuthDepartureRequestGroup? group,
  ]) {
    final generation = ++_preparationGeneration;
    _pendingResume = null;
    final scope = _preparationScope;
    final guard = _guard;
    final blockers = <Future<void>>[?_preparationInFlight, ?_resumeInFlight];
    final attachmentStop = _stopAttachmentTransfers();
    _preparationCount++;

    final Future<void> operation;
    if (blockers.isEmpty) {
      operation = Future<void>.sync(
        () => _prepareCapturedScope(scope, guard, group),
      );
    } else {
      operation = Future.wait(
        blockers.map(_settleRegardless),
      ).then((_) => _prepareCapturedScope(scope, guard, group));
    }

    late final Future<void> tracked;
    tracked = operation.whenComplete(() => attachmentStop).whenComplete(() {
      _preparationCount--;
      if (identical(_preparationInFlight, tracked)) {
        _preparationInFlight = null;
      }
    });
    _preparationInFlight = tracked;
    return _AuthDeparturePreparationRequest(
      scope: scope,
      generation: generation,
      work: tracked,
    );
  }

  Future<void> _prepareCapturedScope(
    Object? scope,
    AuthDeparturePreparation? guard,
    _AuthDepartureRequestGroup? group,
  ) async {
    if (scope == null || guard == null) return;
    if (identical(_preparedScope, scope)) return;

    final currentGroup = _requestGroup;
    if (currentGroup != null &&
        !identical(group, currentGroup) &&
        identical(scope, currentGroup.scope)) {
      currentGroup.independentlyFenced = true;
    }
    try {
      await guard();
    } on Object {
      if (group != null) group.preparationFailed = true;
      rethrow;
    }
    final unsettledGroup = _requestGroup;
    if (unsettledGroup != null && identical(scope, unsettledGroup.scope)) {
      unsettledGroup.preparationSucceeded = true;
    }
    if (identical(_preparationScope, scope)) {
      _preparedScope = scope;
    }
  }

  Future<void> _settleBinding(Object owner, Object scope) async {
    while (true) {
      final transitions = <Future<void>>[
        ?_preparationInFlight,
        ?_resumeInFlight,
      ];
      if (transitions.isEmpty) break;
      await Future.wait(transitions);
      if (!identical(_owner, owner) || !identical(_preparationScope, scope)) {
        return;
      }
    }
    if (!identical(_owner, owner) || !identical(_preparationScope, scope)) {
      return;
    }
    final pendingResume = _pendingResume;
    if (pendingResume != null && identical(pendingResume.scope, scope)) {
      await _resumePreparedScope(pendingResume);
    }
  }

  Future<void> _resumePreparedScope(
    _CoordinatorAuthDepartureResumeHandle handle,
  ) async {
    if (_authDepartureRequestCount > 0) return;
    if (!_isCurrent(handle)) return;
    final preparation = _preparationInFlight;
    if (preparation != null) await preparation;
    if (_authDepartureRequestCount > 0) return;
    if (!_isCurrent(handle)) return;
    final activeResume = _resumeInFlight;
    if (activeResume != null) {
      await activeResume;
      return;
    }
    if (!identical(_preparedScope, handle.scope)) return;

    _pendingResume = handle;
    if (_owner == null) return;
    final resume = _resume;
    if (resume == null) {
      _preparedScope = null;
      if (identical(_pendingResume, handle)) _pendingResume = null;
      return;
    }

    late final Future<void> tracked;
    tracked = Future<void>.sync(resume)
        .then((_) {
          if (identical(_preparedScope, handle.scope)) {
            _preparedScope = null;
          }
          if (identical(_pendingResume, handle)) {
            _pendingResume = null;
          }
        })
        .whenComplete(() {
          if (identical(_resumeInFlight, tracked)) {
            _resumeInFlight = null;
          }
        });
    _resumeInFlight = tracked;
    await tracked;
  }

  bool _isCurrent(_CoordinatorAuthDepartureResumeHandle handle) {
    return handle.generation == _preparationGeneration &&
        identical(handle.scope, _preparationScope);
  }

  AuthAccountReplacementLease? tryBeginAccountReplacement() {
    if (_activeAuthTransition != null || _pendingAuthDepartures.isNotEmpty) {
      return null;
    }
    final lease = AuthAccountReplacementLease._(this);
    _activeAuthTransition = lease;
    unawaited(_stopAttachmentTransfers());
    return lease;
  }

  /// Waits for an older sign-in/departure, then excludes newer sign-ins.
  Future<AuthDepartureLease> beginAuthDeparture() {
    final firstRequest = _authDepartureRequestCount++ == 0;
    unawaited(_stopAttachmentTransfers());
    try {
      _fenceAuthDeparture(firstRequest);
      // log-hygiene: ignore the original fence failure is returned unchanged
    } on Object catch (error, stackTrace) {
      if (--_authDepartureRequestCount == 0) _requestGroup = null;
      return Future<AuthDepartureLease>.error(error, stackTrace);
    }
    final pending = Completer<AuthDepartureLease>();
    _pendingAuthDepartures.add(pending);
    _grantNextAuthDeparture();
    return pending.future;
  }

  /// An authoritative wipe discovered in an attachment probe must release
  /// its transfer before acquiring departure, which joins active transfers.
  AuthDepartureLease? tryBeginAttachmentDeparture(bool Function() claim) {
    if (isAuthTransitionPending || !claim()) return null;
    final lease = AuthDepartureLease._(this);
    _activeAuthTransition = lease;
    _authDepartureRequestCount++;
    unawaited(_stopAttachmentTransfers());
    try {
      _fenceAuthDeparture(true);
      return lease;
    } on Object {
      // The initiating auth operation reports the original fence failure.
      lease.release();
      rethrow;
    }
  }

  void _fenceAuthDeparture(bool firstRequest) {
    if (firstRequest) {
      final group = _AuthDepartureRequestGroup(_preparationScope);
      _requestGroup = group;
      if (_owner != null) group.release = _captureLocalRelease?.call();
    }
    _fence?.call();
  }

  void _releaseAuthTransition(Object lease) {
    if (!identical(_activeAuthTransition, lease)) return;
    _activeAuthTransition = null;
    try {
      if (lease is AuthDepartureLease && --_authDepartureRequestCount == 0) {
        final group = _requestGroup;
        _requestGroup = null;
        if (group != null && group.preparationFailed) _releaseLocally(group);
      }
      if (lease is AuthAccountReplacementLease) {
        for (final reconcile in _accountReplacementReleaseListeners.toList()) {
          reconcile();
        }
      }
    } finally {
      _grantNextAuthDeparture();
    }
  }

  void _releaseLocally(_AuthDepartureRequestGroup group) {
    final elapsed = Stopwatch()..start();
    final fields = {
      'stage': LogValue.token('local_departure_release'),
      'operationId': LogValue.count(++_nextReleaseOperationId),
    };
    final logger = AppLogger.instance;
    logger.event(LogEvents.syncAuthenticationStarted, fields: fields);
    var failureReason = 'relay_release_threw';
    try {
      var decision = _decideLocalRelease(group);
      final released =
          decision == AuthDepartureLocalReleaseDecision.releasedRelayOnly;
      final releasePreview = group.releasePreview;
      if (released && releasePreview != null) {
        failureReason = 'preview_rearm_threw';
        decision = switch (releasePreview()) {
          true => AuthDepartureLocalReleaseDecision.releasedPreviewRearmed,
          false => AuthDepartureLocalReleaseDecision.releasedPreviewDeclined,
          null => AuthDepartureLocalReleaseDecision.releasedNoBridge,
        };
      }
      logger.event(
        released
            ? LogEvents.syncAuthenticationOk
            : LogEvents.syncAuthenticationBlocked,
        fields: {
          ...fields,
          'reason': LogValue.token(decision.reason),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        },
      );
    } on Object {
      logger.event(
        LogEvents.syncAuthenticationFailed,
        fields: {
          ...fields,
          'reason': LogValue.token(failureReason),
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
          'errorCode': LogValue.errorCode(
            AppErrorCode.syncAuthUnexpectedException,
          ),
        },
      );
    }
  }

  AuthDepartureLocalReleaseDecision _decideLocalRelease(
    _AuthDepartureRequestGroup group,
  ) {
    if (_preparationCount > 0 || _resumeInFlight != null) {
      return AuthDepartureLocalReleaseDecision.workInFlight;
    }
    if (group.preparationSucceeded) {
      return AuthDepartureLocalReleaseDecision.committed;
    }
    if (group.bindingChanged) {
      return AuthDepartureLocalReleaseDecision.bindingChanged;
    }
    final release = group.release;
    if (release == null || group.independentlyFenced) {
      return AuthDepartureLocalReleaseDecision.noRelayRight;
    }
    return release();
  }

  void _grantNextAuthDeparture() {
    if (_activeAuthTransition != null || _pendingAuthDepartures.isEmpty) return;
    final lease = AuthDepartureLease._(this);
    _activeAuthTransition = lease;
    _pendingAuthDepartures.removeAt(0).complete(lease);
  }
}

final class _CoordinatorAuthDepartureResumeHandle
    implements AuthDepartureResumeHandle {
  const _CoordinatorAuthDepartureResumeHandle(
    this._coordinator, {
    required this.scope,
    required this.generation,
  });

  final AuthDepartureCoordinator _coordinator;
  final Object scope;
  final int generation;

  @override
  Future<void> resume() => _coordinator._resumePreparedScope(this);
}

final class _AuthDeparturePreparationRequest {
  const _AuthDeparturePreparationRequest({
    required this.scope,
    required this.generation,
    required this.work,
  });

  final Object? scope;
  final int generation;
  final Future<void> work;
}

Future<void> _settleRegardless(Future<void> work) async {
  try {
    await work;
    // log-hygiene: ignore a later explicit preparation retries the transition
  } on Object {
    // A later explicit preparation is allowed to retry a failed transition.
  }
}
