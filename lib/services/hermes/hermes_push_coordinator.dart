// SPDX-License-Identifier: MIT
import '../../core/async/bounded.dart';
import '../../core/navigation/notification_open_timing.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/utils/log_ref.dart';
import '../../features/desktop_takeover/application/desktop_attention_route.dart';
import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';
import 'dart:async';
import 'dart:collection';

import 'hermes_push_signal.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../../features/hermes/hermes_messenger.dart';
import '../../features/chat/domain/hermes_notification_preview.dart';

typedef HermesPushConversationLookup =
    Future<int?> Function({
      required String gatewayId,
      required String channelId,
    });

/// Resolved from the unlocked partition, with the runtime as a remote fallback.
typedef HermesE2eNavigationTarget = ({
  int? conversationId,
  bool desktopAttention,
  String? failureCode,
  bool Function() isCurrent,
});

/// Authentication-fenced relay catch-up operations for the active identity.
final class HermesPushActiveSession {
  const HermesPushActiveSession({
    required this.identity,
    required this.generation,
    required this.synchronizeNow,
    required this.synchronizeThrough,
  });

  final Object identity;
  final int generation;
  final Future<void> Function() synchronizeNow;
  final Future<bool> Function({required String gatewayId, required int cursor})
  synchronizeThrough;
}

/// Reports a legacy push failure with its origin: the relay session the
/// coordinator's reader returned before a local route's first await, or once a
/// catch-up's active session resolved. It is null when none was published, no
/// reader is set, or the catch-up failed before that read.
typedef HermesPushFailureCallback =
    void Function(Object error, StackTrace stackTrace, Object? origin);

/// Turns durable native hints into serialized catch-up and optional routing.
final class HermesPushCoordinator {
  HermesPushCoordinator({
    required Stream<HermesPushSignal> signalStream,
    required Future<List<HermesPushSignal>> Function() loadPendingSignals,
    required Future<void> Function(HermesPushSignal signal) acknowledgeSignal,
    required Future<HermesPushActiveSession?> Function() activeSession,
    required bool Function(Object identity, int generation) identityIsCurrent,
    required HermesPushConversationLookup findConversationId,
    required FutureOr<void> Function(int conversationId) openConversation,
    this.openHermesLanding,
    this.resolveE2eNavigation,
    this.resolveLocalE2eNavigation,
    this.catchUpE2eWake,
    this.resolveLocalNavigation,
    this.openLocalConversation,
    this.openMessage,
    this.routeNotification,
    this.acceptNotification,
    this.findNotificationMessage,
    this.showPreview,
    this.previewsEnabled,
    this.isConversationOpen,
    List<Duration> retryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 16),
      Duration(seconds: 30),
    ],
    Object? Function()? readRelaySession,
    HermesPushFailureCallback? onFailure,
  }) : _signalStream = signalStream,
       _loadPendingSignals = loadPendingSignals,
       _acknowledgeSignal = acknowledgeSignal,
       _activeSession = activeSession,
       _identityIsCurrent = identityIsCurrent,
       _findConversationId = findConversationId,
       _openConversation = openConversation,
       _retryDelays = List.unmodifiable(retryDelays),
       _readRelaySession = readRelaySession,
       _onFailure = onFailure {
    if (retryDelays.isEmpty || retryDelays.any((delay) => delay.isNegative)) {
      throw ArgumentError.value(retryDelays, 'retryDelays');
    }
  }

  final Future<HermesNotificationMessage?> Function({
    required String gatewayId,
    required String channelId,
    required String eventId,
  })?
  findNotificationMessage;
  final Future<void> Function(HermesPushSignal, HermesNotificationPreview)?
  showPreview;
  final Future<bool> Function()? previewsEnabled;
  final bool Function(int)? isConversationOpen;
  final Future<HermesE2eNavigationTarget?> Function(HermesPushSignal)?
  resolveE2eNavigation;
  final Future<HermesE2eNavigationTarget?> Function(HermesPushSignal)?
  resolveLocalE2eNavigation;

  /// Returns a current-owner check once durable receipt permits a wake ACK.
  /// Observation must end when the second argument completes.
  final Future<bool Function()?> Function(HermesPushSignal, Future<void>)?
  catchUpE2eWake;

  /// Local binding lookup fenced by the unlocked partition, independent of
  /// relay readiness. A miss retains the existing synchronized fallback.
  final Future<HermesE2eNavigationTarget?> Function(HermesPushSignal)?
  resolveLocalNavigation;
  final FutureOr<void> Function(
    int conversationId,
    int? messageId,
    bool Function() isCurrent,
  )?
  openLocalConversation;
  final Map<String, Future<bool>> _localRoutes = {};
  final Map<String, NotificationOpenTiming> _timings = {};
  final Map<String, Stopwatch> _queued = {};
  final void Function()? openHermesLanding;
  final FutureOr<void> Function(int conversationId, int messageId)? openMessage;
  final Future<void> Function(Future<void> Function())? routeNotification;
  final void Function() Function()? acceptNotification;
  int _latestTapSequence = 0;
  final _tapIntents = <String, ({int sequence, Completer<void> superseded})>{};
  final _tapAdmissions = <String, void Function()>{};
  final Stream<HermesPushSignal> _signalStream;
  final Future<List<HermesPushSignal>> Function() _loadPendingSignals;
  final Future<void> Function(HermesPushSignal signal) _acknowledgeSignal;
  final Future<HermesPushActiveSession?> Function() _activeSession;
  final bool Function(Object identity, int generation) _identityIsCurrent;
  final HermesPushConversationLookup _findConversationId;
  final FutureOr<void> Function(int conversationId) _openConversation;
  final List<Duration> _retryDelays;

  /// Reads the published relay session synchronously. A local route reads it
  /// before its first await; a catch-up reads it once its active session has
  /// resolved. Only a routed tap's ACK-only retry and the active session lookup
  /// come before that read, so their failures report a null origin; the main
  /// acknowledgement comes after it and reports a non-null origin. The shell
  /// restarts nothing for a non-null origin that is no longer published, so a
  /// replacement published since then keeps running.
  final Object? Function()? _readRelaySession;
  final HermesPushFailureCallback? _onFailure;
  final LinkedHashMap<String, HermesPushSignal> _pending = LinkedHashMap();
  final Map<String, Stopwatch> _routeWatches = {};
  final Set<String> _routedTapKeys = <String>{};
  // Local navigation can finish before catch-up. Only taps that completed both
  // may bypass session work when their native ACK needs another attempt.
  final Set<String> _caughtUpTapKeys = <String>{};
  final Map<String, int> _missingBindingAttempts = <String, int>{};

  // Encrypted wakes run beside the drain, one attempt per record key.
  static const _maximumWakes = 4;
  final Map<String, Future<void>> _wakes = {};
  final Set<Completer<void>> _wakeReleases = {};

  StreamSubscription<HermesPushSignal>? _subscription;
  Future<void>? _activeWork;
  Timer? _retryTimer;
  int _retryAttempt = 0;
  bool _started = false;
  bool _disposed = false;
  bool _rerunRequested = false;

  final _admission = Completer<void>();

  /// Initial discovery has settled and every discovered tap owns admission.
  /// Remote catch-up remains owned by [start]. Failure is reported by its
  /// caller; this barrier also settles on failure or disposal.
  Future<void> get admitted => _admission.future;

  void _completeAdmission() {
    if (!_admission.isCompleted) _admission.complete();
  }

  Future<void> start() async {
    if (_started || _disposed) throw StateError('coordinator is not startable');
    _started = true;
    try {
      _subscription = _signalStream.listen(_enqueue);
      for (final signal in await _loadPendingSignals()) {
        _enqueue(signal, coldStart: true);
      }
    } finally {
      _completeAdmission();
    }
    await retryPending();
  }

  Future<void> retryPending() {
    if (!_started || _disposed || _pending.isEmpty) return Future.value();
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAttempt = 0;
    if (_activeWork != null) _rerunRequested = true;
    final work = _runPending();
    if (_wakes.isEmpty) return work;
    return work.then((_) => Future.wait(_wakes.values.toList()));
  }

  void _startLocalRoutes() {
    if (resolveLocalNavigation == null) return;
    for (final signal in _pending.values) {
      final key = signal.coalescingKey;
      if (signal.kind != HermesPushSignalKind.tap ||
          _isE2e(signal) ||
          _routedTapKeys.contains(key) ||
          _localRoutes.containsKey(key)) {
        continue;
      }
      final timing = _timings[key]!;
      late final Future<bool> work;
      work = timing.run(() => _routeLocal(signal)).then((routed) {
        if (!routed && identical(_localRoutes[key], work)) {
          unawaited(_localRoutes.remove(key));
        }
        return routed;
      });
      _localRoutes[key] = work;
    }
  }

  Future<void> _runPending() {
    if (!_started || _disposed || _pending.isEmpty) return Future.value();
    for (final key in _pending.keys) {
      _queued.putIfAbsent(key, () {
        _timings[key]?.stage('coordinator_queued');
        return Stopwatch()..start();
      });
    }
    _startLocalRoutes();
    final active = _activeWork;
    if (active != null) return active;
    late final Future<void> work;
    work = _drain().whenComplete(() {
      if (identical(_activeWork, work)) _activeWork = null;
      if (_rerunRequested && !_disposed) {
        unawaited(_runPending());
      } else if (_pending.isNotEmpty && !_disposed) {
        _scheduleRetry();
      } else {
        _retryAttempt = 0;
      }
    });
    _activeWork = work;
    return work;
  }

  Future<void> waitForIdle() async {
    while (_activeWork != null || _wakes.isNotEmpty) {
      await Future.wait([?_activeWork, ..._wakes.values]);
      await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _completeAdmission();
    _retryTimer?.cancel();
    _retryTimer = null;
    await _subscription?.cancel();
    for (final release in _wakeReleases) {
      if (!release.isCompleted) release.complete();
    }
    await _activeWork;
    await Future.wait(_wakes.values.toList());
    await Future.wait(_localRoutes.values);
    for (final release in _tapAdmissions.values) {
      release();
    }
    _tapAdmissions.clear();
    _tapIntents.clear();
    _pending.clear();
    _routedTapKeys.clear();
    _caughtUpTapKeys.clear();
    _routeWatches.clear();
    _missingBindingAttempts.clear();
    _localRoutes.clear();
    _timings.clear();
    _queued.clear();
  }

  void _enqueue(HermesPushSignal signal, {bool coldStart = false}) {
    if (_disposed) return;
    final key = signal.coalescingKey;
    final current = _pending[key];
    if (current == signal) return;
    if (current?.kind == HermesPushSignalKind.tap &&
        signal.kind == HermesPushSignalKind.wake) {
      return;
    }
    if (signal.kind == HermesPushSignalKind.tap) {
      _tapIntents[key] = (
        sequence: ++_latestTapSequence,
        superseded: Completer<void>(),
      );
      for (final entry in _tapIntents.entries) {
        if (entry.key == key || entry.value.superseded.isCompleted) continue;
        entry.value.superseded.complete();
        if (_routedTapKeys.add(entry.key)) {
          _timings[entry.key]?.stage('tap_superseded');
        }
        _tapAdmissions.remove(entry.key)?.call();
      }
    }
    if (signal.kind == HermesPushSignalKind.tap &&
        !_routedTapKeys.contains(key) &&
        !_tapAdmissions.containsKey(key)) {
      final timing = _timings.putIfAbsent(key, NotificationOpenTiming.new);
      timing.stage('tap_received');
      final release = timing.run(() => acceptNotification?.call());
      if (release != null) _tapAdmissions[key] = release;
    }
    if (_isE2e(signal) &&
        signal.kind == HermesPushSignalKind.tap &&
        !_routeWatches.containsKey(key) &&
        !_routedTapKeys.contains(key)) {
      _routeWatches[key] = Stopwatch()..start();
      AppLogger.instance.event(
        LogEvents.apiAgentNotificationRouteStarted,
        releaseVisible: true,
        fields: {
          'transport': LogValue.token('e2e'),
          'trigger': LogValue.token(coldStart ? 'cold_start' : 'running'),
          'binding': LogValue.ref(LogRef.gateway(signal.gatewayId!)),
        },
      );
    }
    _missingBindingAttempts.remove(key);
    _pending[key] = signal;
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAttempt = 0;
    _rerunRequested = true;
    unawaited(_runPending());
  }

  Future<void> _drain() async {
    _rerunRequested = false;
    final entries = _pending.entries.toList(growable: false);
    for (final entry in entries) {
      if (_disposed) return;
      if (_pending[entry.key] != entry.value) continue;
      if (_isE2e(entry.value) &&
          entry.value.kind == HermesPushSignalKind.wake) {
        _startE2eWake(entry.key, entry.value);
        continue;
      }
      late final bool handled;
      try {
        final timing = _timings[entry.key];
        timing?.stage(
          'coordinator_queue',
          duration: _queued.remove(entry.key)?.elapsed ?? Duration.zero,
        );
        handled = await (timing == null
            ? _handle(entry.value)
            : timing.run(() => _handle(entry.value)));
      } finally {
        if (entry.value.kind == HermesPushSignalKind.tap) {
          _tapAdmissions.remove(entry.key)?.call();
        }
      }
      if (_disposed) return;
      if (handled) _settle(entry.key, entry.value);
    }
  }

  void _settle(String key, HermesPushSignal signal) {
    if (_pending[key] != signal) return;
    _pending.remove(key);
    if (!_isE2e(signal)) _routedTapKeys.remove(key);
    _caughtUpTapKeys.remove(key);
    _routeWatches.remove(key);
    _missingBindingAttempts.remove(key);
    final localRoute = _localRoutes.remove(key);
    if (localRoute != null) unawaited(localRoute);
    _tapIntents.remove(key);
    _timings.remove(key);
    _queued.remove(key);
  }

  void _startE2eWake(String key, HermesPushSignal signal) {
    // A held wake keeps its record pending; the drain continues to other taps.
    if (_wakes.containsKey(key) || _wakes.length >= _maximumWakes) return;
    _wakes[key] = _dispatch(signal).then((handled) {
      _wakes.remove(key);
      if (_disposed) return;
      if (handled) _settle(key, signal);
      // A same-key record that replaced this wake during its attempt found
      // the key held, so the drain left it without a retry.
      if (_activeWork == null && _pending.isNotEmpty) _scheduleRetry();
    });
  }

  void _scheduleRetry() {
    // A pending wake with an attempt in flight retries after that attempt.
    if (_disposed ||
        _retryTimer != null ||
        _pending.keys.every(_wakes.containsKey)) {
      return;
    }
    final index = _retryAttempt.clamp(0, _retryDelays.length - 1);
    _retryAttempt++;
    final scheduled = _retryDelays[index];
    final delay =
        _missingBindingAttempts.isNotEmpty &&
            scheduled > const Duration(seconds: 2)
        ? const Duration(seconds: 2)
        : scheduled;
    for (final entry in _pending.entries) {
      _timings[entry.key]?.stage('retry_scheduled', delay: delay);
    }
    _retryTimer = Timer(delay, () {
      for (final entry in _pending.entries) {
        _timings[entry.key]?.stage('retry_started', delay: delay);
      }
      _retryTimer = null;
      unawaited(_runPending());
    });
  }

  Future<bool> _routeLocal(HermesPushSignal signal) async {
    // Read before the first await: a late failure names the session the route
    // started on, so the shell never retires a replacement for it.
    final origin = _readRelaySession?.call();
    final key = signal.coalescingKey;
    final timing = _timings[key]!;
    final intent = _tapIntents[key]!;
    bool isCurrentTap() => intent.sequence == _latestTapSequence;
    var routed = false;
    Future<void> route() async {
      final target = await timing.measure(
        'local_target_lookup',
        () => resolveLocalNavigation!(signal),
      );
      if (_disposed ||
          !isCurrentTap() ||
          target == null ||
          !target.isCurrent() ||
          target.failureCode != null ||
          target.conversationId == null) {
        return;
      }
      HermesNotificationMessage? message;
      try {
        message = await timing.measure(
          'local_message_lookup',
          () async => findNotificationMessage?.call(
            gatewayId: signal.gatewayId!,
            channelId: signal.channelId!,
            eventId: signal.eventId!,
          ),
        );
      } on Object {
        AppLogger.instance.event(LogEvents.apiHermesNotificationLookupDegraded);
      }
      if (_disposed || !isCurrentTap() || !target.isCurrent()) return;
      // No remote cursor or message arrival is required to read this binding.
      // The ordinary notification route validates deletion and local messages.
      if (openLocalConversation case final navigate?) {
        await navigate(
          target.conversationId!,
          message?.conversationId == target.conversationId
              ? message?.localMessageId
              : null,
          () => !_disposed && isCurrentTap() && target.isCurrent(),
        );
      } else {
        await _openConversation(target.conversationId!);
      }
      if (_disposed || !isCurrentTap() || !target.isCurrent()) return;
      _routedTapKeys.add(key);
      routed = true;
      _tapAdmissions.remove(key)?.call();
    }

    void reportFailure(Object error, StackTrace stackTrace) {
      AppLogger.instance.event(
        LogEvents.apiHermesNotificationLookupDegraded,
        fields: asyncFailureFields(
          error,
          source: 'hermes_push_coordinator',
          operation: 'local_route',
          category: 'navigation',
        ),
      );
      _onFailure?.call(error, stackTrace, origin);
    }

    // A superseded lookup may finish later, but must not retain admission or
    // delay catch-up. Its captured sequence fences every late navigation.
    // Keep reporting failures even after the race has released admission.
    Future<void> untilSuperseded() => Future.any([
      route().catchError(reportFailure),
      intent.superseded.future,
    ]);
    await Future<void>.sync(() {
      if (routeNotification case final admission?) {
        return admission(untilSuperseded);
      }
      return untilSuperseded();
    }).catchError(reportFailure);
    return routed || intent.superseded.isCompleted;
  }

  bool _tapIsSuperseded(HermesPushSignal signal) =>
      (_tapIntents[signal.coalescingKey]?.sequence ?? _latestTapSequence) <
      _latestTapSequence;

  Future<bool> _handle(HermesPushSignal signal) async {
    final local = _localRoutes[signal.coalescingKey];
    if (local != null) await local;
    final route = routeNotification;
    if (_routedTapKeys.contains(signal.coalescingKey) ||
        signal.kind != HermesPushSignalKind.tap ||
        route == null) {
      return _dispatch(signal);
    }
    var handled = false;
    await route(() async {
      handled = await _dispatch(signal);
    });
    return handled;
  }

  Future<bool> _dispatch(HermesPushSignal signal) {
    // Set once the active session resolves, so a later failure names the
    // session published as its catch-up began; an earlier one reports null.
    Object? origin;
    return Future<bool>.sync(() async {
      final key = signal.coalescingKey;
      if (signal.kind == HermesPushSignalKind.tap &&
          _routedTapKeys.contains(key) &&
          (_isE2e(signal) || _caughtUpTapKeys.contains(key))) {
        await _acknowledgeSignal(signal);
        return true;
      }
      // Mailbox cursors and the sentinel channel never enter legacy sync.
      if (_isE2e(signal)) {
        if (signal.kind == HermesPushSignalKind.tap) return _routeE2e(signal);
        return _handleE2eWake(signal);
      }
      final timing = NotificationOpenTiming.current;
      final active = await (timing == null
          ? _activeSession()
          : timing.measure('session', _activeSession));
      if (active == null) return false;
      origin = _readRelaySession?.call();
      Future<bool> through() => active.synchronizeThrough(
        gatewayId: signal.gatewayId!,
        cursor: signal.cursor!,
      );
      if (signal.kind == HermesPushSignalKind.resync) {
        await active.synchronizeNow();
      } else if (!await (timing == null
          ? through()
          : timing.measure('sync_through', through))) {
        return false;
      }
      if (!_identityIsCurrent(active.identity, active.generation)) return false;

      if (signal.kind == HermesPushSignalKind.tap &&
          !_routedTapKeys.contains(key)) {
        Future<int?> lookup() => _findConversationId(
          gatewayId: signal.gatewayId!,
          channelId: signal.channelId!,
        );
        final conversationId = await (timing == null
            ? lookup()
            : timing.measure('conversation_lookup', lookup));
        if (_disposed ||
            !_identityIsCurrent(active.identity, active.generation)) {
          return false;
        }
        if (_tapIsSuperseded(signal)) {
          _caughtUpTapKeys.add(key);
          await _acknowledgeSignal(signal);
          return true;
        }
        if (conversationId != null) {
          HermesNotificationMessage? message;
          try {
            Future<HermesNotificationMessage?> lookupMessage() async =>
                findNotificationMessage?.call(
                  gatewayId: signal.gatewayId!,
                  channelId: signal.channelId!,
                  eventId: signal.eventId!,
                );
            message = await (timing == null
                ? lookupMessage()
                : timing.measure('message_lookup', lookupMessage));
          } on Object {
            // Lookup is optional navigation detail. Keep the chat reachable;
            // database/platform exceptions may contain private text.
            AppLogger.instance.event(
              LogEvents.apiHermesNotificationLookupDegraded,
            );
          }
          if (_disposed ||
              !_identityIsCurrent(active.identity, active.generation)) {
            return false;
          }
          if (_tapIsSuperseded(signal)) {
            _caughtUpTapKeys.add(key);
            await _acknowledgeSignal(signal);
            return true;
          }
          final messageId = message?.localMessageId;
          if (message?.conversationId == conversationId &&
              messageId != null &&
              openMessage != null) {
            await openMessage!(conversationId, messageId);
          } else {
            await _openConversation(conversationId);
          }
          _routedTapKeys.add(key);
        } else {
          final attempts = (_missingBindingAttempts[key] ?? 0) + 1;
          _missingBindingAttempts[key] = attempts;
          if (attempts <= 3) return false;
          openHermesLanding?.call();
          _routedTapKeys.add(key);
        }
      }

      if (signal.kind == HermesPushSignalKind.tap) {
        _caughtUpTapKeys.add(key);
      }
      if (signal.kind == HermesPushSignalKind.wake) {
        // Optional local content must never hold up the durable wake ACK.
        unawaited(_publishPreview(signal, active));
      }
      await _acknowledgeSignal(signal);
      return true;
    }).then(
      (handled) => handled,
      onError: (Object error, StackTrace stackTrace) {
        if (_isE2e(signal) && signal.kind == HermesPushSignalKind.tap) {
          AppLogger.instance.event(
            LogEvents.apiAgentNotificationRouteFailed,
            releaseVisible: true,
            fields: {
              'errorCode': LogValue.errorCode(
                error is TimeoutException
                    ? AppErrorCode.agentNotificationTimeout
                    : AppErrorCode.agentNotificationTargetUnavailable,
              ),
              'errorRuntimeType': LogValue.errorType(error),
              'retained': LogValue.flag(true),
              'timedOut': LogValue.flag(error is TimeoutException),
              'code': LogValue.token(
                error is TimeoutException ? 'timeout' : 'target_unavailable',
              ),
            },
          );
        }
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncHermesSessionTimedOut
              : LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_push_coordinator',
            operation: 'handle',
            category: 'sync',
          ),
        );

        if (!_isE2e(signal)) _onFailure?.call(error, stackTrace, origin);
        return false;
      },
    );
  }

  bool _isE2e(HermesPushSignal signal) =>
      signal.channelId == 'e2e' && signal.eventId?.startsWith('e2e:') == true;

  /// Acknowledges only the exact native record, once its receipt is proven.
  Future<bool> _handleE2eWake(HermesPushSignal signal) async {
    final catchUp = catchUpE2eWake;
    if (catchUp == null) return false;
    final watch = Stopwatch()..start();
    final binding = LogRef.gateway(signal.gatewayId!);
    AppLogger.instance.event(
      LogEvents.apiE2eWakeStarted,
      fields: {'binding': LogValue.ref(binding)},
    );
    final release = Completer<void>();
    _wakeReleases.add(release);
    final bool Function()? current;
    try {
      current = await boundedOr<bool Function()?>(
        Future.sync(() => catchUp(signal, release.future)),
        fallback: null,
        within: InteractionBudgets.network,
        onFailure: LogEvents.apiE2eWakeFailed,
        fields: {'binding': LogValue.ref(binding)},
      );
    } finally {
      _wakeReleases.remove(release);
      if (!release.isCompleted) release.complete();
    }
    if (_disposed ||
        _pending[signal.coalescingKey] != signal ||
        current == null ||
        !current()) {
      AppLogger.instance.event(
        LogEvents.apiE2eWakeDegraded,
        fields: {
          'binding': LogValue.ref(binding),
          'retained': LogValue.flag(true),
          'durationMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return false;
    }
    await _acknowledgeSignal(signal);
    AppLogger.instance.event(
      LogEvents.apiE2eNativeWakeOk,
      fields: {
        'binding': LogValue.ref(binding),
        'operation': LogValue.token('journal_ack'),
        'durationMs': LogValue.elapsed(watch.elapsed),
      },
    );
    return true;
  }

  Future<bool> _routeE2e(HermesPushSignal signal) async {
    final key = signal.coalescingKey;
    var local = false;
    final target = await bounded(
      Future.sync(() async {
        final saved = await resolveLocalE2eNavigation?.call(signal);
        if (saved != null) {
          local = true;
          return saved;
        }
        if (resolveLocalE2eNavigation != null) {
          AppLogger.instance.event(
            LogEvents.apiAgentNotificationRouteDegraded,
            releaseVisible: true,
            fields: {
              'reason': LogValue.token('local_target_unavailable'),
              'retained': LogValue.flag(true),
              'errorRuntimeType': LogValue.errorType(
                StateError('local_target_unavailable'),
              ),
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentNotificationTargetUnavailable,
              ),
            },
          );
        }
        return resolveE2eNavigation?.call(signal);
      }),
      within: InteractionBudgets.hermesRead,
      onTimeout: LogEvents.apiAgentNotificationRouteDegraded,
      fields: {
        'errorCode': LogValue.errorCode(
          AppErrorCode.agentNotificationTargetUnavailable,
        ),
        'reason': LogValue.token('resolution_unavailable'),
        'retained': LogValue.flag(true),
      },
    );
    if (_disposed) return false;
    if (_tapIsSuperseded(signal)) {
      await _acknowledgeSignal(signal);
      return true;
    }
    if (target == null || !target.isCurrent()) {
      AppLogger.instance.event(
        LogEvents.apiAgentNotificationRouteDegraded,
        releaseVisible: true,
        fields: {
          'reason': LogValue.token('runtime_not_ready'),
          'retained': LogValue.flag(true),
          'errorRuntimeType': LogValue.errorType(
            StateError('runtime_not_ready'),
          ),
          'errorCode': LogValue.errorCode(
            AppErrorCode.agentNotificationTargetUnavailable,
          ),
        },
      );
      return false;
    }
    final failure = target.failureCode;
    if (failure != null) {
      AppLogger.instance.event(
        LogEvents.apiAgentNotificationRouteFailed,
        releaseVisible: true,
        fields: {
          'errorCode': LogValue.errorCode(failure),
          'errorRuntimeType': LogValue.errorType(
            StateError('notification_target'),
          ),
          'retained': LogValue.flag(false),
        },
      );
    } else {
      if (target.desktopAttention) {
        final open = DesktopAttentionEntrypoint.open;
        if (open == null || !await open(signal.gatewayId!)) {
          AppLogger.instance.event(
            LogEvents.apiAgentNotificationRouteFailed,
            releaseVisible: true,
            fields: {
              'errorCode': LogValue.errorCode(
                AppErrorCode.agentNotificationTargetUnavailable,
              ),
              'errorRuntimeType': LogValue.errorType(
                StateError('desktop_target'),
              ),
              'retained': LogValue.flag(true),
            },
          );
          return false;
        }
      } else {
        await _openConversation(target.conversationId!);
      }
      _routedTapKeys.add(key);
      if (_routedTapKeys.length > 128) {
        _routedTapKeys.remove(_routedTapKeys.first);
      }
      AppLogger.instance.event(
        LogEvents.apiAgentNotificationRouteOk,
        releaseVisible: true,
        fields: {
          'decision': LogValue.token(
            target.desktopAttention
                ? 'desktop_attention'
                : local
                ? 'latest_local'
                : 'latest_conversation',
          ),
          'elapsedMs': LogValue.elapsed(
            _routeWatches[key]?.elapsed ?? Duration.zero,
          ),
          if (target.conversationId != null)
            'conversation': LogValue.ref(LogRef.rowId(target.conversationId!)),
        },
      );
    }
    await _acknowledgeSignal(signal);
    return true;
  }

  Future<void> _publishPreview(
    HermesPushSignal signal,
    HermesPushActiveSession active,
  ) async {
    try {
      final lookup = findNotificationMessage;
      final sink = showPreview;
      if (lookup == null ||
          sink == null ||
          !await (previewsEnabled?.call() ?? Future.value(false))) {
        return;
      }
      final message = await lookup(
        gatewayId: signal.gatewayId!,
        channelId: signal.channelId!,
        eventId: signal.eventId!,
      );
      if (_disposed ||
          message == null ||
          !_identityIsCurrent(active.identity, active.generation) ||
          (isConversationOpen?.call(message.conversationId) ?? false) ||
          !await (previewsEnabled?.call() ?? Future.value(false))) {
        return;
      }
      if (_disposed ||
          !_identityIsCurrent(active.identity, active.generation)) {
        return;
      }
      final preview = buildHermesNotificationPreview(
        inboundAssistant: message.inboundAssistant,
        title: message.title,
        text: message.text,
        markdown: message.markdown,
        sender: message.sender,
        promptBody: message.promptBody,
        mediaKind: message.mediaKind,
      );
      if (preview != null) await sink(signal, preview);
    } on Object {
      // A platform exception can echo private arguments; log only the outcome.
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
    }
  }
}
