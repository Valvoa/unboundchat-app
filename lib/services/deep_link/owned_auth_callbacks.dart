// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:crypto/crypto.dart' show sha256;

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

import '../../core/config/backend_build_profile.dart';
import '../../core/errors/exceptions.dart';

import '../storage/secure_supabase_auth_storage.dart';
import '../logging/failure_diagnosis.dart';

/// Only categorical outcomes may cross the callback boundary.
enum OwnedAuthCallbackDisposition {
  ignored,
  completed,
  recoveryReady,
  cancelled,
  expired,
  refused,
  unavailable,
}

enum OwnedAuthRecoveryState { none, ready, unavailable }

/// Only request kind and categorical outcome leave the owned route.
final class OwnedAuthCallbackOutcome {
  const OwnedAuthCallbackOutcome(this.kind, this.disposition);
  final AuthCallbackKind kind;
  final OwnedAuthCallbackDisposition disposition;
}

/// Device-local proof of one originating request. Contains no SDK credentials.
final class OwnedAuthIntent {
  OwnedAuthIntent._(
    this._journal,
    this._handler, {
    required bool settled,
    this.loopback = false,
    void Function()? onSelected,
  }) : _settled = settled,
       _onSelected = onSelected;

  AuthCallbackIntent _journal;
  final OwnedAuthCallbackHandler _handler;

  /// Runs once when a selected callback starts, before its handler or
  /// retirement. A provider error never reaches the handler, so this is the
  /// requester's only notice that a cancel can no longer replace the outcome.
  final void Function()? _onSelected;

  bool _settled;
  bool _retired = false;
  bool _selected = false;
  bool _claiming = false;
  final _completion = Completer<OwnedAuthCallbackDisposition>();
  Completer<OwnedAuthCallbackDisposition>? _result;
  _CallbackValue? _early;
  Future<void>? _effect;
  Future<void>? _armingResult;
  Future<void>? _armingJoined;
  Future<void>? _abandonment;
  Future<void>? _retirement;
  Future<void>? _passwordUpdate;
  bool _expiryNotified = false;
  bool _recoveryUnavailable = false;
  bool _unavailableNotified = false;
  bool _noticeDismissed = false;

  AuthCallbackKind get kind => _journal.kind;
  final bool loopback;

  // Domain separation keeps the encrypted journal's instance identifier local.
  String get callbackState => sha256
      .convert('auth_callback_state:${_journal.instance}'.codeUnits)
      .toString();

  Uri customSchemeRedirect(String address) {
    final uri = Uri.parse(address);
    return uri.replace(
      queryParameters: {...uri.queryParameters, 'state': callbackState},
    );
  }
}

/// A non-authorizing exact dismissal target; never grants token effects.
final class OwnedAuthRecoveryDismissal {
  OwnedAuthRecoveryDismissal._(this._owner, this._intent);
  final OwnedAuthCallbacks _owner;
  final Object _intent;
}

/// Runs under the caller's real account lease. It must call [claimOwned] inside
/// that lease before dispatch, then prove profile and partition before success.
typedef OwnedAuthCallbackHandler =
    Future<OwnedAuthCallbackDisposition> Function(
      OwnedAuthIntent intent,
      String code,
    );

/// One app-wide owner for cold and warm callbacks; never an SDK event observer.
final class OwnedAuthCallbacks {
  OwnedAuthCallbacks({
    required SecureSupabaseAuthStorage storage,
    required String? Function() currentUserId,
    required DateTime Function() clock,
    required String? Function() currentSessionDigest,
    required bool Function(String provedUserId) hasRecoveryAdoptionProof,
    required OwnedAuthCallbackHandler coldRecoveryHandler,
  }) : _storage = storage,
       _currentUserId = currentUserId,
       _clock = clock,
       _currentSessionDigest = currentSessionDigest,
       _hasRecoveryAdoptionProof = hasRecoveryAdoptionProof,
       _coldRecoveryHandler = coldRecoveryHandler;

  final SecureSupabaseAuthStorage _storage;
  final String? Function() _currentUserId;
  final DateTime Function() _clock;
  final String? Function() _currentSessionDigest;
  final bool Function(String provedUserId) _hasRecoveryAdoptionProof;
  final OwnedAuthCallbackHandler _coldRecoveryHandler;
  OwnedAuthIntent? _intent;
  OwnedAuthIntent? _recoveryAuthority;
  Object? _recoveryNotice;
  // A late native duplicate of a proved Google link must stay quiet after its
  // journal retires. Keep one fingerprint rather than retaining the raw code.
  String? _completedGoogleCodeDigest;
  Future<void>? _recovery;
  Future<void>? _preparation;
  bool _disposed = false;
  final _recoveryStates = StreamController<OwnedAuthRecoveryState>.broadcast();
  final _outcomes = StreamController<OwnedAuthCallbackOutcome>.broadcast();
  Future<void>? _expiredCleanup;
  OwnedAuthRecoveryState _publishedRecoveryState = OwnedAuthRecoveryState.none;
  Timer? _expiryTimer;
  Future<void>? _disposal;
  Future<void>? _authRetirements;
  int _recoveryAdoptionEpoch = 0;
  // Auth-event retirements in invocation order. A later success settles an
  // earlier failure; an earlier success never settles a later failure.
  int _retirementOrder = 0;
  int _failedRetirementOrder = 0;
  int _settledRetirementOrder = 0;
  bool get _retirementFailed =>
      _failedRetirementOrder > _settledRetirementOrder;

  Stream<OwnedAuthRecoveryState> get recoveryStateStream =>
      _recoveryStates.stream;
  Stream<OwnedAuthCallbackOutcome> get outcomeStream => _outcomes.stream;
  bool get hasPendingRecovery =>
      _intent?.kind == AuthCallbackKind.passwordRecovery ||
      _recoveryAuthority != null;

  bool hasSelectedCallback(OwnedAuthIntent intent) => intent._selected;
  bool hasAdoptionProof(String provedUserId) =>
      _hasRecoveryAdoptionProof(provedUserId);
  bool matchesOriginPartition(OwnedAuthIntent intent) =>
      _currentUserId() == intent._journal.expectedUserId;

  void _publishOutcome(
    OwnedAuthIntent intent,
    OwnedAuthCallbackDisposition disposition,
  ) {
    if (!_outcomes.isClosed &&
        disposition != OwnedAuthCallbackDisposition.ignored) {
      _outcomes.add(OwnedAuthCallbackOutcome(intent.kind, disposition));
    }
  }

  void _expire(OwnedAuthIntent intent) {
    if (intent._expiryNotified) return;
    _reportCallbackRefusal('link_expired', intent: intent);
    intent._expiryNotified = true;
    intent._retired = true;
    intent._early = null;
    // A notice the user already closed on a quarantined claim stays closed.
    if (intent.kind == AuthCallbackKind.passwordRecovery &&
        !intent._noticeDismissed &&
        (intent._selected || identical(_recoveryAuthority, intent))) {
      _recoveryNotice = intent;
    }
    if (intent._effect == null && !intent._completion.isCompleted) {
      intent._completion.complete(OwnedAuthCallbackDisposition.expired);
    }
    _publishOutcome(intent, OwnedAuthCallbackDisposition.expired);
    _publishRecoveryState();
    _expiredCleanup = abandon(intent).catchError((Object error) {
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.syncAuthObservationTimedOut
            : LogEvents.syncAuthObservationDegraded,
        fields: asyncFailureFields(
          error,
          source: 'owned_auth_callbacks',
          operation: 'expire',
          category: 'sync',
        ),
      );

      // Uncertain encrypted cleanup retains the journal and categorical debt.
      _publishOutcome(intent, OwnedAuthCallbackDisposition.unavailable);
    });
  }

  /// An explicit withdrawal joins actual work; an unknown claimed exchange
  /// remains quarantined and cannot be replaced by a new preparation.
  Future<bool> cancelPendingRecovery() async {
    await _joinAuthRetirements();
    await _expiredCleanup;
    final intent = _intent ?? _recoveryAuthority;
    if (intent == null) return true;
    if (intent.kind != AuthCallbackKind.passwordRecovery) return false;
    await abandon(intent);
    return !identical(_intent, intent) &&
        !identical(_recoveryAuthority, intent);
  }

  /// App-wide actual auth events synchronously fence the exact form before any
  /// fresh handle can be captured. Initial-session replay is excluded by caller.
  /// A held PUT joins first; its unknown claimed/committed debt is never erased.
  Future<void> invalidateRecoveryAuthority() {
    // This epoch governs publication of a cold form, not a claimed exchange.
    // A legitimate SDK signed-in event during token exchange must remain valid.
    _recoveryAdoptionEpoch++;
    if (_disposed) return Future<void>.value();
    final intent = _recoveryAuthority;
    if (intent != null) {
      intent._retired = true;
      _publishRecoveryUnavailable(intent);
    }
    // Invoke now: storage serializes the actual phase observation with SDK
    // writes. Delaying invocation until another cleanup joins could retire a
    // newly proved workflow instead of the ready owner at this event boundary.
    final order = ++_retirementOrder;
    final retirement = _storage.retireRecoveryReadyAfterAuthEvent();
    final work = _completeAuthRetirement(retirement, intent);
    _observeAuthRetirement(
      work,
      intent,
      order: order,
      operation: 'invalidate_recovery_authority',
    );
    return work;
  }

  Future<void> _observeAuthRetirement(
    Future<void> work,
    OwnedAuthIntent? intent, {
    required int order,
    required String operation,
  }) {
    final observed = work.then<void>(
      (_) {
        if (order <= _settledRetirementOrder) return;
        _settledRetirementOrder = order;
        _publishRecoveryState();
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncAuthObservationTimedOut
              : LogEvents.syncAuthObservationDegraded,
          fields: asyncFailureFields(
            error,
            source: 'owned_auth_callbacks',
            operation: operation,
            category: 'sync',
          ),
        );

        if (order > _failedRetirementOrder) _failedRetirementOrder = order;
        _publishRecoveryState();
        if (intent != null) _publishRecoveryUnavailable(intent);
      },
    );
    final previous = _authRetirements;
    _authRetirements = Future.wait<void>([
      ?previous,
      observed,
    ]).then<void>((_) {});
    return observed;
  }

  Future<void> _completeAuthRetirement(
    Future<String?> retirement,
    OwnedAuthIntent? intent,
  ) async {
    final retiredInstance = await retirement;
    if (intent == null) return;
    await join(intent);
    if (retiredInstance == intent._journal.instance &&
        identical(_recoveryAuthority, intent)) {
      _recoveryAuthority = null;
      _expiryTimer?.cancel();
      _publishRecoveryState();
    }
    // Null means the store observed no ready owner, including a held PUT's
    // claimed/committed phase. Preserve that exact debt after the effect joins.
  }

  /// Nothing else retries a failed event retirement, so an explicit request
  /// retries it once. Its debt stays until an actual retirement succeeds.
  Future<void> _joinAuthRetirements() async {
    var retried = false;
    while (true) {
      final observed = _authRetirements;
      await observed;
      if (!identical(observed, _authRetirements)) continue;
      if (!_retirementFailed) return;
      if (retried || _disposed) throw const AuthCallbackStorageUnavailable();
      retried = true;
      final order = ++_retirementOrder;
      final intent = _recoveryAuthority;
      final retirement = _storage.retireRecoveryReadyAfterAuthEvent();
      await _observeAuthRetirement(
        _completeAuthRetirement(retirement, intent),
        intent,
        order: order,
        operation: 'retry_recovery_retirement',
      );
    }
  }

  void _publishRecoveryUnavailable(OwnedAuthIntent intent) {
    intent._recoveryUnavailable = true;
    _publishRecoveryState();
    if (intent._unavailableNotified) return;
    intent._unavailableNotified = true;
    _publishOutcome(intent, OwnedAuthCallbackDisposition.unavailable);
  }

  bool isRecoveryPasswordUpdateInProgress(OwnedAuthIntent intent) =>
      identical(_recoveryAuthority, intent) && intent._passwordUpdate != null;

  OwnedAuthRecoveryDismissal? captureRecoveryDismissal() {
    final intent =
        _recoveryAuthority ??
        (_intent?.kind == AuthCallbackKind.passwordRecovery
            ? _intent
            : _recoveryNotice);
    return _disposed || intent == null
        ? null
        : OwnedAuthRecoveryDismissal._(this, intent);
  }

  /// Must run under the account lease. A stale Close cannot withdraw a newer
  /// request; unknown claimed/committed debt is preserved rather than erased.
  /// Close of an unknown claimed exchange dismisses only its in-memory notice:
  /// the journal and its quarantine stay until start-up cleanup.
  Future<bool> dismissRecovery(OwnedAuthRecoveryDismissal dismissal) async {
    if (!identical(dismissal._owner, this)) return false;
    final intent = dismissal._intent;
    if (!identical(_intent, intent) && !identical(_recoveryAuthority, intent)) {
      if (!identical(_recoveryNotice, intent)) return false;
      _recoveryNotice = null;
      _publishRecoveryState();
      return true;
    }
    if (intent is! OwnedAuthIntent) return false;
    await abandon(intent);
    final dismissed =
        !identical(_intent, intent) && !identical(_recoveryAuthority, intent);
    if (dismissed && identical(_recoveryNotice, intent)) {
      _recoveryNotice = null;
      _publishRecoveryState();
    }
    if (!dismissed &&
        identical(_intent, intent) &&
        identical(_recoveryNotice, intent)) {
      intent._noticeDismissed = true;
      _recoveryNotice = null;
      _publishRecoveryState();
      return true;
    }
    return dismissed;
  }

  void _publishRecoveryState() {
    final state = recoveryState;
    if (state == _publishedRecoveryState || _recoveryStates.isClosed) return;
    _publishedRecoveryState = state;
    _recoveryStates.add(state);
  }

  void _watchExpiry(OwnedAuthIntent intent) {
    _expiryTimer?.cancel();
    final remaining = intent._journal.expiresAt.difference(_clock());
    _expiryTimer = Timer(
      remaining.isNegative ? Duration.zero : remaining,
      () => _expire(intent),
    );
  }

  OwnedAuthRecoveryState get recoveryState {
    final intent = _recoveryAuthority;
    // Retirement debt alone has nothing to show or close: it refuses new
    // requests and adoption, and makes any held form unavailable below.
    if (_disposed) return OwnedAuthRecoveryState.none;
    if (intent == null) {
      return _recoveryNotice == null
          ? OwnedAuthRecoveryState.none
          : OwnedAuthRecoveryState.unavailable;
    }
    return recoveryAuthority == null
        ? OwnedAuthRecoveryState.unavailable
        : OwnedAuthRecoveryState.ready;
  }

  OwnedAuthIntent? get recoveryAuthority {
    final intent = _recoveryAuthority;
    return intent != null &&
            !_retirementFailed &&
            !intent._recoveryUnavailable &&
            isActive(intent) &&
            (intent._passwordUpdate != null
                ? _recoveryPartitionIsProved(intent._journal)
                : _recoveryIdentityIsProved(intent._journal)) &&
            (intent._journal.phase == AuthCallbackPhase.recoveryReady ||
                intent._passwordUpdate != null)
        ? intent
        : null;
  }

  /// Initialization reconciles preparing/claimed and cold Google in storage.
  Future<void> recover() {
    final existing = _recovery;
    if (existing != null) return existing;
    final work = _recover();
    _recovery = work;
    return work.whenComplete(() {
      if (identical(_recovery, work)) _recovery = null;
      _publishRecoveryState();
    });
  }

  Future<void> _recover() async {
    await _joinAuthRetirements();
    final epoch = _recoveryAdoptionEpoch;
    final journal = await _storage.readCallbackIntent();
    if (_disposed ||
        epoch != _recoveryAdoptionEpoch ||
        _retirementFailed ||
        journal == null ||
        _intent != null ||
        _recoveryAuthority != null) {
      return;
    }
    if (journal.kind != AuthCallbackKind.passwordRecovery ||
        !_clock().isBefore(journal.expiresAt)) {
      return;
    }
    final intent = OwnedAuthIntent._(
      journal,
      _coldRecoveryHandler,
      settled: true,
    );
    if (journal.phase == AuthCallbackPhase.ready &&
        journal.expectedUserId == _currentUserId()) {
      _intent = intent;
      _watchExpiry(intent);
    } else if (journal.phase == AuthCallbackPhase.recoveryReady &&
        _recoveryIdentityIsProved(journal)) {
      _recoveryAuthority = intent;
      _watchExpiry(intent);
    }
  }

  Future<OwnedAuthIntent> prepare(
    AuthCallbackKind kind, {
    required String? expectedUserId,
    required DateTime expiresAt,
    OwnedAuthCallbackHandler? warmHandler,
    void Function()? onSelected,
    bool loopback = false,
  }) async {
    // Reserve before the first await. Two foreground requests cannot race the
    // journal's one verifier even if the secure store itself is asynchronous.
    if (_disposed || _preparation != null) {
      throw const AuthCallbackStorageUnavailable();
    }
    final settled = Completer<void>();
    _preparation = settled.future;
    try {
      await _joinAuthRetirements();
      await recover();
      final existing = _intent ?? _recoveryAuthority;
      if (existing != null && !_clock().isBefore(existing._journal.expiresAt)) {
        _expire(existing);
      }
      await _expiredCleanup;
      if (_disposed ||
          _intent != null ||
          _recoveryAuthority != null ||
          expectedUserId != _currentUserId() ||
          !_clock().isBefore(expiresAt) ||
          kind == AuthCallbackKind.google && warmHandler == null) {
        throw const AuthCallbackStorageUnavailable();
      }
      final journal = await _storage.prepareCallbackIntent(
        kind,
        expectedUserId: expectedUserId,
        expiresAt: expiresAt,
      );
      final intent = OwnedAuthIntent._(
        journal,
        warmHandler ?? _coldRecoveryHandler,
        settled: kind == AuthCallbackKind.google,
        loopback: loopback,
        onSelected: onSelected,
      );
      _intent = intent;
      _recoveryNotice = null;
      if (kind == AuthCallbackKind.passwordRecovery) {
        _completedGoogleCodeDigest = null;
      }
      _publishRecoveryState();
      _watchExpiry(intent);
      if (!isOwned(intent)) throw const AuthCallbackStorageUnavailable();
      return intent;
    } finally {
      settled.complete();
      _preparation = null;
    }
  }

  /// Arm only after the SDK has actually persisted this request's verifier.
  Future<void> arm(OwnedAuthIntent intent) async {
    _requireOwned(intent);
    final existing = intent._armingResult;
    if (existing != null) {
      await existing;
      return;
    }
    final joined = Completer<void>();
    intent._armingJoined = joined.future;
    final result = _arm(intent).whenComplete(joined.complete);
    intent._armingResult = result;
    await result;
  }

  Future<void> _arm(OwnedAuthIntent intent) async {
    _requireOwned(intent);
    intent._journal = await _storage.armCallbackIntent(intent._journal);
    _requireOwned(intent);
    _startSelected(intent);
  }

  /// Email preparation has joined and released its account lease, not timed out.
  void markPreparationSettled(OwnedAuthIntent intent) {
    _requireOwned(intent);
    intent._settled = true;
    _startSelected(intent);
  }

  /// A retained proof cannot be adopted after cancellation, expiry or departure.
  bool isActive(OwnedAuthIntent intent) =>
      !_disposed &&
      !intent._retired &&
      (identical(_intent, intent) || identical(_recoveryAuthority, intent)) &&
      _clock().isBefore(intent._journal.expiresAt);

  bool isOwned(OwnedAuthIntent intent) =>
      isActive(intent) &&
      (identical(_intent, intent) &&
              intent._journal.expectedUserId == _currentUserId() ||
          identical(_recoveryAuthority, intent) &&
              _recoveryIdentityIsProved(intent._journal));

  /// Trusted service-only proof: token dispatch has not been invoked. This
  /// withdraws a matching claim without changing any SDK/session identity.
  Future<void> retireUndispatchedClaim(OwnedAuthIntent intent) async {
    if (!identical(_intent, intent) ||
        !intent._claiming ||
        intent._effect == null) {
      throw const AuthCallbackStorageUnavailable();
    }
    final current = await _storage.readCallbackIntent();
    if (current?.instance != intent._journal.instance ||
        current?.kind != intent.kind ||
        (current?.phase != AuthCallbackPhase.claimed &&
            current?.phase != AuthCallbackPhase.ready)) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (current == null) throw const AuthCallbackStorageUnavailable();
    intent._journal = current;
    await _retire(intent);
  }

  /// Only a joined, definite token rejection with unchanged origin may release
  /// a claim. Transport errors and uncertain effects keep their quarantine.
  Future<bool Function()> retireRejectedExchange(
    OwnedAuthIntent intent, {
    required bool Function() isCurrent,
  }) async {
    bool originIsCurrent() =>
        !_disposed &&
        !_retirementFailed &&
        matchesOriginPartition(intent) &&
        isCurrent();
    bool claimIsCurrent() =>
        originIsCurrent() &&
        identical(_intent, intent) &&
        (intent.kind == AuthCallbackKind.passwordRecovery ||
            intent.kind == AuthCallbackKind.google) &&
        intent._selected &&
        intent._claiming &&
        intent._effect != null;
    // Expiry forbids adoption, but a definite negative reply can still retire
    // this exact claim and resume its unchanged origin after the deadline.
    if (!claimIsCurrent()) {
      throw const AuthCallbackStorageUnavailable();
    }
    final journal = await _storage.readCallbackIntent();
    final canonical = await _storage.accessToken();
    if (!claimIsCurrent() ||
        journal?.instance != intent._journal.instance ||
        journal?.phase != AuthCallbackPhase.claimed ||
        canonical != intent._journal.previousSession) {
      throw const AuthCallbackStorageUnavailable();
    }
    await _retire(intent);
    return originIsCurrent;
  }

  /// A joined, definite rejection of a typed recovery code with unchanged
  /// origin returns the claim to ready, so the person can retype the code
  /// until the request expires. Links keep [retireRejectedExchange]; transport
  /// errors and uncertain effects keep their quarantine.
  Future<void> releaseRejectedRecoveryClaim(
    OwnedAuthIntent intent, {
    required bool Function() isCurrent,
  }) async {
    bool claimIsCurrent() =>
        !_disposed &&
        !_retirementFailed &&
        matchesOriginPartition(intent) &&
        isCurrent() &&
        identical(_intent, intent) &&
        intent.kind == AuthCallbackKind.passwordRecovery &&
        intent._selected &&
        intent._claiming &&
        intent._effect != null;
    final clock = Stopwatch()..start();
    try {
      if (!claimIsCurrent() ||
          intent._journal.phase != AuthCallbackPhase.claimed) {
        throw const AuthCallbackStorageUnavailable();
      }
      intent._journal = await _storage.releaseRejectedRecoveryClaim(
        intent._journal,
        isCurrent: claimIsCurrent,
      );
      intent._claiming = false;
    } catch (error) {
      final refused = error is AuthCallbackStorageUnavailable;
      AppLogger.instance.event(
        refused
            ? LogEvents.syncAuthenticationBlocked
            : LogEvents.syncAuthenticationFailed,
        fields: {
          'stage': LogValue.token('callback_release'),
          'reason': LogValue.token(
            refused ? 'release_refused' : 'release_failed',
          ),
          'kind': LogValue.name(intent.kind),
          'operationId': LogValue.count(identityHashCode(intent)),
          'elapsedMs': LogValue.elapsed(clock.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            refused
                ? AppErrorCode.syncAuthCallbackRejected
                : AppErrorCode.syncAuthListenerFailed,
          ),
        },
      );
      rethrow;
    }
    AppLogger.instance.event(
      LogEvents.syncAuthenticationOk,
      fields: {
        'stage': LogValue.token('callback_release'),
        'kind': LogValue.name(intent.kind),
        'operationId': LogValue.count(identityHashCode(intent)),
        'elapsedMs': LogValue.elapsed(clock.elapsed),
      },
    );
  }

  /// Selected outcomes include final durable cleanup, not just handler return.
  Future<OwnedAuthCallbackDisposition> outcome(OwnedAuthIntent intent) =>
      intent._completion.future;

  /// Hold the caller's real auth lease until every admitted setup/effect joins.
  Future<void> join(OwnedAuthIntent intent) async {
    await intent._armingJoined;
    await intent._effect;
    await intent._passwordUpdate;
  }

  bool _recoveryIdentityIsProved(AuthCallbackIntent journal) {
    final digest = journal.provedSessionDigest;
    return digest != null &&
        digest == _currentSessionDigest() &&
        _recoveryPartitionIsProved(journal);
  }

  bool _recoveryPartitionIsProved(AuthCallbackIntent journal) {
    final candidate = journal.recoveryUserId;
    return candidate != null &&
        candidate == _currentUserId() &&
        _hasRecoveryAdoptionProof(candidate);
  }

  void _requireOwned(OwnedAuthIntent intent) {
    if (!isOwned(intent)) throw const AuthCallbackStorageUnavailable();
  }

  /// Invoke inside the actual account-replacement lease, immediately before
  /// exchange. Returning a claimed record never proves app identity by itself.
  Future<AuthCallbackIntent> claimOwned(OwnedAuthIntent intent) async {
    _requireOwned(intent);
    if (!identical(_intent, intent) ||
        !intent._selected ||
        !intent._settled ||
        intent._claiming ||
        intent._journal.phase != AuthCallbackPhase.ready) {
      throw const AuthCallbackStorageUnavailable();
    }
    intent._claiming = true;
    intent._journal = await _storage.claimCallbackIntent(intent._journal);
    _requireOwned(intent);
    return intent._journal;
  }

  /// Valid duplicates share the selected future synchronously. Malformed or
  /// foreign links do not spend a request's authority or retain their contents.
  Future<OwnedAuthCallbackDisposition> observe(Uri uri) => _observe(uri);

  /// Only the bound listener's closure may deliver to its exact request owner.
  /// OS scheme delivery always enters [observe], including provider errors.
  Future<OwnedAuthCallbackDisposition> observeLoopback(
    OwnedAuthIntent intent,
    Uri uri,
  ) => _observe(uri, loopbackIntent: intent);

  Future<OwnedAuthCallbackDisposition> _observe(
    Uri uri, {
    OwnedAuthIntent? loopbackIntent,
  }) {
    final intent = _intent;
    // Explicit intents and other platforms can bypass Android's manifest.
    // Refuse foreign endpoints before they can change recovery UI or authority.
    if (!_isCallbackEndpoint(uri)) {
      _reportCallbackRefusal(
        'callback_endpoint_invalid',
        intent: intent,
        error: const FormatException('Callback endpoint refused'),
      );
      return Future.value(OwnedAuthCallbackDisposition.ignored);
    }
    if (intent != null) {
      var authenticated = identical(loopbackIntent, intent) && intent.loopback;
      if (loopbackIntent == null &&
          !intent.loopback &&
          uri.toString().length <= 8192) {
        try {
          authenticated =
              uri.queryParametersAll['state']?.singleOrNull ==
              intent.callbackState;
          // log-hygiene: ignore malformed transport is reported below without callback content.
        } on FormatException {
          authenticated = false;
        }
      }
      if (!authenticated) {
        AppLogger.instance.event(
          LogEvents.syncAuthenticationBlocked,
          fields: {
            'stage': LogValue.token('callback_transport'),
            'operationId': LogValue.count(identityHashCode(intent)),
            'errorRuntimeType': LogValue.errorType(
              const FormatException('Callback transport refused'),
            ),
            'errorCode': LogValue.errorCode(
              AppErrorCode.syncAuthCallbackRejected,
            ),
          },
        );
        return Future.value(OwnedAuthCallbackDisposition.ignored);
      }
    } else if (loopbackIntent != null) {
      return Future.value(OwnedAuthCallbackDisposition.ignored);
    }
    final value = _parse(uri);
    final code = value?.code;
    final lateGoogleDuplicate =
        intent == null &&
        code != null &&
        _completedGoogleCodeDigest != null &&
        _completedGoogleCodeDigest == _codeDigest(code);
    final ownEndpoint =
        uri.scheme.toLowerCase() == BackendBuildProfile.selected.authScheme &&
        uri.authority.toLowerCase() == 'auth-callback';
    if (ownEndpoint &&
        !lateGoogleDuplicate &&
        (intent == null && _recoveryAuthority == null ||
            value == null &&
                intent != null &&
                intent.kind == AuthCallbackKind.passwordRecovery &&
                isOwned(intent))) {
      // A notice grants no token effects. Malformed links do not spend a valid
      // pending request; links without an owner still get an exact Close.
      _reportCallbackRefusal(
        intent == null ? 'callback_owner_missing' : 'callback_payload_invalid',
        intent: intent,
      );
      _recoveryNotice ??= intent ?? Object();
      _publishRecoveryState();
    }
    if (ownEndpoint &&
        intent != null &&
        !_clock().isBefore(intent._journal.expiresAt)) {
      if (intent.kind == AuthCallbackKind.passwordRecovery) {
        _recoveryNotice = intent;
        _publishRecoveryState();
      }
      _expire(intent);
      return Future.value(OwnedAuthCallbackDisposition.expired);
    }
    if (value == null ||
        intent == null ||
        !isOwned(intent) ||
        intent._journal.phase == AuthCallbackPhase.recoveryReady) {
      return Future.value(OwnedAuthCallbackDisposition.ignored);
    }
    final existing = intent._result;
    if (existing != null) return existing.future;
    if (intent._journal.phase != AuthCallbackPhase.preparing &&
        intent._journal.phase != AuthCallbackPhase.ready) {
      return Future.value(OwnedAuthCallbackDisposition.ignored);
    }
    final result = intent._completion;
    intent._result = result;
    intent._selected = true;
    intent._early = value;
    _startSelected(intent);
    return result.future;
  }

  void _reportCallbackRefusal(
    String reason, {
    OwnedAuthIntent? intent,
    Object error = const AuthCallbackStorageUnavailable(),
  }) {
    AppLogger.instance.event(
      LogEvents.syncAuthenticationBlocked,
      fields: {
        'stage': LogValue.token('callback_admission'),
        'reason': LogValue.token(reason),
        if (intent != null) 'kind': LogValue.name(intent.kind),
        if (intent != null)
          'operationId': LogValue.count(identityHashCode(intent)),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.syncAuthCallbackRejected),
      },
    );
  }

  void _startSelected(OwnedAuthIntent intent) {
    if (!intent._selected ||
        intent._effect != null ||
        !intent._settled ||
        intent._journal.phase != AuthCallbackPhase.ready) {
      return;
    }
    final value = intent._early;
    if (value == null) return;
    intent._early = null;
    intent._onSelected?.call();
    // Future.sync retains the real handler lifetime even if dispose arrives
    // before its first await. No timeout frees this ownership.
    intent._effect = Future<void>.sync(() => _dispatch(intent, value));
  }

  Future<void> _dispatch(OwnedAuthIntent intent, _CallbackValue value) async {
    var outcome = OwnedAuthCallbackDisposition.unavailable;
    Object? failure;
    final clock = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.syncAuthenticationStarted,
      fields: {
        'stage': LogValue.token('callback_dispatch'),
        'kind': LogValue.name(intent.kind),
        'operationId': LogValue.count(identityHashCode(intent)),
      },
    );
    try {
      _requireOwned(intent);
      final providerError = value.error;
      if (providerError != null) {
        outcome = providerError;
      } else {
        final code = value.code;
        if (code == null) throw const AuthCallbackStorageUnavailable();
        outcome = await intent._handler(intent, code);
        // A handler that forgot claim cannot make SDK session events into proof.
        final provedRollback =
            outcome == OwnedAuthCallbackDisposition.cancelled ||
            outcome == OwnedAuthCallbackDisposition.refused ||
            outcome == OwnedAuthCallbackDisposition.expired;
        if (intent._journal.phase != AuthCallbackPhase.claimed ||
            ((!isActive(intent)) && !provedRollback)) {
          outcome = OwnedAuthCallbackDisposition.unavailable;
        }
      }
      if (outcome == OwnedAuthCallbackDisposition.recoveryReady) {
        final epoch = _recoveryAdoptionEpoch;
        final journal = await _storage.readCallbackIntent();
        if (journal?.instance != intent._journal.instance ||
            journal?.phase != AuthCallbackPhase.recoveryReady ||
            intent.kind != AuthCallbackKind.passwordRecovery ||
            _disposed ||
            intent._retired ||
            epoch != _recoveryAdoptionEpoch ||
            _retirementFailed) {
          throw const AuthCallbackStorageUnavailable();
        }
        if (journal == null || !_recoveryIdentityIsProved(journal)) {
          throw const AuthCallbackStorageUnavailable();
        }
        intent._journal = journal;
        _recoveryAuthority = intent;
        _recoveryNotice = null;
        _intent = null;
        _publishRecoveryState();
      } else if (outcome != OwnedAuthCallbackDisposition.unavailable &&
          outcome != OwnedAuthCallbackDisposition.ignored) {
        if (intent.kind == AuthCallbackKind.passwordRecovery) {
          _recoveryNotice = intent;
        } else if (outcome == OwnedAuthCallbackDisposition.completed) {
          final code = value.code;
          if (code != null) _completedGoogleCodeDigest = _codeDigest(code);
        }
        await _retire(intent);
      }
    } catch (error) {
      failure = error;
      outcome = OwnedAuthCallbackDisposition.unavailable;
    }
    final successful =
        outcome == OwnedAuthCallbackDisposition.completed ||
        outcome == OwnedAuthCallbackDisposition.recoveryReady;
    final unavailable = outcome == OwnedAuthCallbackDisposition.unavailable;
    final cancelled = outcome == OwnedAuthCallbackDisposition.cancelled;
    final timedOut = failure != null && failureIsTimedOut(failure);
    AppLogger.instance.event(
      successful
          ? LogEvents.syncAuthenticationOk
          : timedOut
          ? LogEvents.syncAuthenticationTimedOut
          : unavailable
          ? LogEvents.syncAuthenticationFailed
          : cancelled
          ? LogEvents.syncAuthenticationCancelled
          : LogEvents.syncAuthenticationBlocked,
      fields: {
        'stage': LogValue.token('callback_dispatch'),
        'kind': LogValue.name(intent.kind),
        'operationId': LogValue.count(identityHashCode(intent)),
        'elapsedMs': LogValue.elapsed(clock.elapsed),
        'outcome': LogValue.name(outcome),
        if (!successful) ...{
          'reason': LogValue.token(
            value.rejectionReason ??
                (unavailable
                    ? 'callback_unavailable'
                    : cancelled
                    ? 'provider_cancelled'
                    : 'callback_rejected'),
          ),
          'errorRuntimeType': LogValue.errorType(
            failure ?? const AuthCallbackStorageUnavailable(),
          ),
          'errorCode': LogValue.errorCode(
            timedOut
                ? AppErrorCode.syncAuthOutcomeUnknown
                : unavailable
                ? AppErrorCode.syncAuthListenerFailed
                : cancelled
                ? AppErrorCode.syncAuthCancelled
                : AppErrorCode.syncAuthCallbackRejected,
          ),
        },
      },
    );
    if (intent.kind == AuthCallbackKind.passwordRecovery &&
        outcome == OwnedAuthCallbackDisposition.unavailable) {
      _recoveryNotice = intent;
    }
    _publishRecoveryState();
    if (!intent._completion.isCompleted) intent._completion.complete(outcome);
    if (!intent._expiryNotified) _publishOutcome(intent, outcome);
  }

  /// The trusted service holds the real account lease for this entire future.
  /// Disposing the shell or coordinator joins the actual PUT and canonical
  /// commit; it cannot remove the quarantined journal while either is held.
  Future<T> withRecoveryPasswordUpdate<T>(
    OwnedAuthIntent intent, {
    required bool Function() isCurrent,
    required Future<T> Function(AuthCallbackIntent claimed) update,
    bool Function(Object error)? refusedWithoutEffect,
  }) async {
    if (!identical(recoveryAuthority, intent) ||
        intent._passwordUpdate != null ||
        !isCurrent()) {
      throw const AuthCallbackStorageUnavailable();
    }
    final joined = Completer<void>();
    intent._passwordUpdate = joined.future;
    final ready = intent._journal;
    var dispatched = false;
    try {
      intent._journal = await _storage.beginRecoveryPasswordUpdate(
        intent._journal,
        isCurrent: () => isActive(intent) && isCurrent(),
      );
      if (!isActive(intent) || !isCurrent()) {
        throw const AuthCallbackStorageUnavailable();
      }
      dispatched = true;
      return await update(intent._journal);
    } catch (error) {
      // The real phase write may have completed before its proof was lost.
      // Do not expose a new form or erase debt using the stale in-memory phase.
      // Only a definite provider refusal of this unchanged session reopens the
      // form; the store refuses when any SDK event or drift joined the claim.
      bool current() => isActive(intent) && isCurrent();
      var reopened = false;
      try {
        if (dispatched &&
            refusedWithoutEffect?.call(error) == true &&
            current()) {
          AuthCallbackIntent? restored;
          try {
            restored = await _storage.restoreRecoveryAfterRefusedUpdate(
              ready,
              intent._journal,
              isCurrent: current,
            );
            // log-hygiene: ignore storage reports storage.auth_persistence.degraded; Save reports the refusal.
          } on Object {
            // The claim stays quarantined and the caller still receives the
            // provider's definite refusal instead of a storage failure.
          }
          if (restored != null) {
            intent._journal = restored;
            reopened = current();
          }
        }
      } finally {
        intent._recoveryUnavailable = !reopened;
      }
      rethrow;
    } finally {
      joined.complete();
      intent._passwordUpdate = null;
      _publishRecoveryState();
      if (identical(_recoveryAuthority, intent) &&
          intent._recoveryUnavailable) {
        _publishRecoveryUnavailable(intent);
      }
    }
  }

  /// Finish a proved recovery workflow only after any actual exchange joins.
  Future<void> finish(OwnedAuthIntent intent) async {
    await intent._effect;
    if (_disposed ||
        intent._retired ||
        !identical(_recoveryAuthority, intent) ||
        !_clock().isBefore(intent._journal.expiresAt)) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (intent._passwordUpdate != null) {
      final journal = await _storage.readCallbackIntent();
      if (journal?.instance != intent._journal.instance ||
          journal?.phase != AuthCallbackPhase.committed ||
          journal == null ||
          !isActive(intent) ||
          !_recoveryIdentityIsProved(journal)) {
        throw const AuthCallbackStorageUnavailable();
      }
      intent._journal = journal;
    } else if (!_recoveryIdentityIsProved(intent._journal)) {
      throw const AuthCallbackStorageUnavailable();
    }
    final epoch = _recoveryAdoptionEpoch;
    await _retire(intent);
    // Retirement may hold real secure-store I/O. An auth event or changed SDK
    // snapshot during that join cannot be reported as a current successful form.
    if (_disposed ||
        epoch != _recoveryAdoptionEpoch ||
        !_recoveryIdentityIsProved(intent._journal)) {
      throw const AuthCallbackStorageUnavailable();
    }
  }

  /// Fence synchronously; join the handler before touching its verifier/journal.
  Future<void> abandon(OwnedAuthIntent intent) =>
      intent._abandonment ??= _abandon(intent);

  Future<void> _abandon(OwnedAuthIntent intent) async {
    if (!identical(_intent, intent) && !identical(_recoveryAuthority, intent)) {
      throw const AuthCallbackStorageUnavailable();
    }
    intent._retired = true;
    intent._early = null;
    await intent._armingJoined;
    await intent._effect;
    await intent._passwordUpdate;
    // A proved handler may already have retired this exact journal while the
    // withdrawal joined it. Reconcile only that memoized actual retirement;
    // an absent or foreign journal without this proof remains unavailable.
    final retirement = intent._retirement;
    if (retirement != null) {
      await retirement;
      return;
    }
    // A held journal write may finish before its throwing caller updates RAM.
    // Consult the durable phase after joining; cleanup cannot erase that debt.
    final journal = await _storage.readCallbackIntent();
    if (journal?.instance != intent._journal.instance) {
      throw const AuthCallbackStorageUnavailable();
    }
    if (journal?.phase != AuthCallbackPhase.claimed &&
        journal?.phase != AuthCallbackPhase.committed) {
      await _retire(intent);
    }
    if (!intent._completion.isCompleted) {
      intent._completion.complete(OwnedAuthCallbackDisposition.cancelled);
    }
  }

  Future<void> _retire(OwnedAuthIntent intent) =>
      intent._retirement ??= _performRetirement(intent);

  Future<void> _performRetirement(OwnedAuthIntent intent) async {
    await _storage.retireCallbackIntent(intent._journal);
    intent._retired = true;
    if (identical(_intent, intent)) _intent = null;
    if (identical(_recoveryAuthority, intent)) _recoveryAuthority = null;
    _expiryTimer?.cancel();
    _publishRecoveryState();
  }

  /// Does not race, detach or cancel the actual provider effect future.
  Future<void> dispose() => _disposal ??= _dispose();

  Future<void> _dispose() async {
    _disposed = true;
    _recoveryNotice = null;
    _completedGoogleCodeDigest = null;
    _expiryTimer?.cancel();
    _publishRecoveryState();
    await _preparation;
    await _recovery;
    await _authRetirements;
    final intent = _intent ?? _recoveryAuthority;
    if (intent == null) {
      await _recoveryStates.close();
      await _outcomes.close();
      return;
    }
    intent._retired = true;
    intent._early = null;
    await intent._armingJoined;
    await intent._effect;
    await intent._passwordUpdate;
    if (!intent._completion.isCompleted) {
      intent._completion.complete(OwnedAuthCallbackDisposition.cancelled);
    }
    await _expiredCleanup;
    await _recoveryStates.close();
    await _outcomes.close();
    // A graceful app shutdown is not withdrawal of the persisted recovery
    // request. Startup reconciles preparing/claimed/Google; ready recovery may
    // resume under the same originating account, verifier and expiry.
  }

  static String _codeDigest(String code) =>
      sha256.convert(code.codeUnits).toString();

  // Windows launches `scheme://auth-callback?…` as `scheme://auth-callback/?…`,
  // so the root path is the same endpoint; any longer path stays foreign.
  static bool _isCallbackEndpoint(Uri uri) =>
      uri.scheme.toLowerCase() == BackendBuildProfile.selected.authScheme &&
      uri.host.toLowerCase() == 'auth-callback' &&
      uri.authority.toLowerCase() == 'auth-callback' &&
      uri.userInfo.isEmpty &&
      !uri.hasPort &&
      (uri.path.isEmpty || uri.path == '/');

  static _CallbackValue? _parse(Uri uri) {
    final raw = uri.toString();
    if (raw.length > 8192 ||
        _controls(raw) ||
        !_isCallbackEndpoint(uri) ||
        uri.hasFragment) {
      return null;
    }
    try {
      final parameters = Map<String, List<String>>.of(uri.queryParametersAll);
      final state = parameters.remove('state');
      if (state != null &&
          (state.length != 1 ||
              !RegExp(r'^[a-f0-9]{64}$').hasMatch(state.single))) {
        return null;
      }
      if (parameters.values.any(
        (values) => values.length != 1 || values.any((v) => _controls(v)),
      )) {
        return null;
      }
      if (parameters.length == 1 && parameters.containsKey('code')) {
        final code = parameters['code']?.single;
        return !RegExp(
                  r'^(?:state=[a-f0-9]{64}&)?code=[^&]+(?:&state=[a-f0-9]{64})?$',
                ).hasMatch(uri.query) ||
                code == null ||
                code.length > 4096 ||
                !RegExp(r'^[A-Za-z0-9._~-]+$').hasMatch(code)
            ? null
            : _CallbackValue.code(code);
      }
      if (!parameters.containsKey('error') ||
          parameters.keys.any(
            (key) =>
                key != 'error' &&
                key != 'error_code' &&
                key != 'error_description',
          )) {
        return null;
      }
      final error = parameters['error']?.single;
      if (error == null ||
          error.isEmpty ||
          error.length > 1024 ||
          (parameters['error_code']?.single.length ?? 0) > 1024 ||
          (parameters['error_description']?.single.length ?? 0) > 4096) {
        return null;
      }
      final providerCode = parameters['error_code']?.single;
      final rejection = authCallbackRejectionDiagnosis(providerCode);
      return _CallbackValue.error(
        providerCode == 'otp_expired' || providerCode == 'flow_state_expired'
            ? OwnedAuthCallbackDisposition.expired
            : rejection != null
            ? OwnedAuthCallbackDisposition.refused
            : error == 'access_denied'
            ? OwnedAuthCallbackDisposition.cancelled
            : OwnedAuthCallbackDisposition.refused,
        rejection?.reason,
      );
      // log-hygiene: ignore malformed URI decoding is a categorical ignored link, never logged with its contents
    } on FormatException {
      return null;
    }
  }

  static bool _controls(String value) => value.codeUnits.any(
    (unit) => unit <= 0x1f || unit >= 0x7f && unit <= 0x9f,
  );
}

final class _CallbackValue {
  const _CallbackValue.code(this.code) : error = null, rejectionReason = null;
  const _CallbackValue.error(this.error, this.rejectionReason) : code = null;
  final String? code;
  final OwnedAuthCallbackDisposition? error;
  final String? rejectionReason;
}
