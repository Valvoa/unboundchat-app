// SPDX-License-Identifier: MIT
part of 'analytics_service.dart';

/// What the telemetry choice read found. Reporting is off unless [answered]
/// holds a saved yes.
enum TelemetryChoiceState {
  /// The stored choice has not been read yet.
  pending,

  /// The stored choice could not be read or had the wrong type.
  unreadable,

  /// A successful read found no answer: no refusal and no explicit opt-in.
  /// Older versions could save a yes without asking.
  unanswered,

  /// A saved or acknowledged yes or no.
  answered,
}

/// Shared consent could not be acknowledged in the backing preferences.
final class TelemetryConsentPersistenceException implements Exception {
  /// Creates a content-free saving refusal; runtime withdrawal stays in force.
  const TelemetryConsentPersistenceException();
  @override
  String toString() => 'Telemetry consent persistence unavailable';
}

/// A choice for a caller with a deadline. [acknowledged] completes once this
/// device has saved the choice, and for a yes read it back with reports on;
/// [completion] once its SDK, tidy-up and report work has finished too. A yes
/// outlives a restart only after its tidy-up has cleared the guard: until then,
/// or when that tidy-up fails [completion], the next launch reads the earlier
/// answer while this process keeps the yes.
typedef TelemetryOptIn = ({Future<void> acknowledged, Future<void> completion});

/// An [AnalyticsTelemetryOptIn.optIn] yes. [isCurrent] holds while no later
/// choice or deadline has replaced it as this device's choice.
typedef TelemetryOptInAttempt = ({
  Future<void> acknowledged,
  Future<void> completion,
  bool Function() isCurrent,
});

/// The writer's choices for a caller with a deadline.
extension AnalyticsTelemetryOptIn on AnalyticsService {
  /// A missing answer or unreadable preferences only suspend reporting.
  bool get hasSavedRefusal => _savedRefusal;

  /// Serialize Android queue deletion with native shutdown and startup.
  void Function() registerCrashQueueCleanup(
    Future<void> Function({required bool prepareForOptIn}) cleanup,
  ) {
    _crashQueueCleanup = cleanup;
    return () {
      if (identical(_crashQueueCleanup, cleanup)) _crashQueueCleanup = null;
    };
  }

  /// Whether this host owns an Android SDK cache.
  bool get hasAndroidCrashCache =>
      Platform.isAndroid || _androidCrashCache != null;

  /// Both the consent writer and SDK startup use Android's app cache.
  Future<Directory>? get androidCrashCache {
    final override = _androidCrashCache;
    if (override != null) return Future.value(override);
    return Platform.isAndroid ? getTemporaryDirectory() : null;
  }

  /// Saves a yes that is acknowledged [within] the budget, queued writes
  /// included, or is retired: then it rewrites no stored answer and nothing it
  /// saves later can turn reports on.
  TelemetryOptInAttempt optIn({required Duration within}) => _optIn(within);

  /// Saves a refusal; reports stop at once. It is acknowledged once this
  /// device has saved and read it back, which waits for no earlier tidy-up;
  /// its own tidy-up is part of the completion.
  TelemetryOptIn optOut() {
    final acknowledged = Completer<void>();
    final completion = _setConsent(false, acknowledged: acknowledged);
    acknowledged.future.ignore();
    completion.then<void>(
      (_) {},
      // log-hygiene: ignore _persistConsent logs it; the caller receives it
      onError: (Object error, StackTrace stack) {
        if (!acknowledged.isCompleted) acknowledged.completeError(error, stack);
      },
    );
    return (acknowledged: acknowledged.future, completion: completion);
  }
}

/// Android's native SDK replays envelopes from Context.getCacheDir()/sentry
/// outside Dart beforeSend. Clear only its cache before granting permission.
/// A failure propagates to the consent writer and prevents SDK startup.
Future<void> discardAndroidCrashQueue(
  Directory cache, {
  bool prepareForOptIn = true,
}) async {
  try {
    await Directory('${cache.path}/sentry').delete(recursive: true);
  } on PathNotFoundException catch (error) {
    // Only ENOENT confirms absence. Metadata lookups can report notFound
    // on other errors, which must instead prevent a new yes.
    final code = error.osError?.errorCode;
    if (code != 2 && !(Platform.isWindows && code == 3)) rethrow;
  }
  if (prepareForOptIn) await ensureAndroidAnrMarker(cache);
}

/// Android 11+ keeps process exits outside the app cache. Sentry Android
/// 8.49.0 checks even the latest ANR against last_anr_report (epoch ms).
/// Preserve the SDK's own progress on restart. If Android evicted the cache,
/// start again from now rather than replaying an exit of unknown consent.
Future<void> ensureAndroidAnrMarker(Directory cache) async {
  if (!SentryConfig.isConfigured) return;
  // SentryOptions.setDsn and StringUtils.calculateStringHash use UTF-8 SHA-1
  // as a positive BigInteger in base 16, without leading zeroes.
  final digest = sha1.convert(utf8.encode(SentryConfig.dsn.trim()));
  final folder = BigInt.parse(digest.toString(), radix: 16).toRadixString(16);
  final marker = File('${cache.path}/sentry/$folder/last_anr_report');
  if (await marker.exists()) {
    final saved = int.tryParse((await marker.readAsString()).trim(), radix: 10);
    if (saved != null && saved > 0) return;
  }
  await marker.parent.create(recursive: true);
  final cutoff = DateTime.now().millisecondsSinceEpoch.toString();
  await marker.writeAsString(cutoff, flush: true);
  if (await marker.readAsString() != cutoff) {
    throw const TelemetryConsentPersistenceException();
  }
}

extension _AnalyticsConsent on AnalyticsService {
  /// Marks a yes not yet acknowledged and keeps the earlier answer: false for
  /// a refusal, true for none. Stored false, this key false or the legacy
  /// false always refuse; with this key true a stored yes is no answer. An
  /// acknowledged yes clears it in its tidy-up and a saved refusal removes it.
  /// A yes retired by its deadline may still land with this key; only this
  /// rule keeps it from being a yes. The key stays on this device: a backup
  /// carries only the compatibility setting, never proof of a yes. A refusal
  /// travels as false, and a guarded yes over no answer does not travel.
  static const _unconfirmedYesKey = 'analytics_enabled_unconfirmed';

  /// Completes once no earlier choice can still store an answer. A refusal
  /// waits only for this, never for an earlier tidy-up.
  static Future<void> Function() _answerWrites = () => Future<void>.value();

  /// The device epoch of this process's acknowledged yes while its tidy-up of
  /// the keys above is pending or failed; a later read here keeps that yes.
  static int? _tidyingYesEpoch;

  /// Device-only proof that this app asked. A backup can carry the old
  /// compatibility bit, but it can never supply permission to send.
  static const _explicitYesKey = 'analytics_enabled_explicit';

  /// The stored answer by the rule of [_unconfirmedYesKey].
  static bool? _storedAnswer(SharedPreferences prefs) {
    final stored = prefs.getBool(AnalyticsService.enabledPreferenceKey);
    final guard = prefs.getBool(_unconfirmedYesKey);
    if (stored == false ||
        guard == false ||
        prefs.getBool(AnalyticsService.legacyCrashReportingPreferenceKey) ==
            false) {
      return false;
    }
    return guard == null && prefs.getBool(_explicitYesKey) == true
        ? stored
        : null;
  }

  bool _ownsDeviceConsent(int revision, int deviceEpoch) =>
      _consentRevision == revision &&
      _observedConsentEpoch == deviceEpoch &&
      AnalyticsService._deviceConsentEpoch == deviceEpoch;

  /// Whether a saved withdrawal since this call retired the work it guards,
  /// even after a later yes.
  bool Function() _consentRetirement() {
    final epoch = AnalyticsService._deviceConsentEpoch;
    return () => !_enabled || AnalyticsService._deviceConsentEpoch != epoch;
  }

  /// Applies both stored inputs. Any refusal wins, and a missing answer is off.
  /// With [restrictOnly] the read can only turn reports off.
  void _applyStoredConsent(
    SharedPreferences prefs,
    int revision,
    int deviceEpoch, {
    bool restrictOnly = false,
  }) {
    // All reads come first, so a wrong type changes no state.
    final stored = prefs.getBool(AnalyticsService.enabledPreferenceKey);
    final legacy = prefs.getBool(
      AnalyticsService.legacyCrashReportingPreferenceKey,
    );
    final answer = _storedAnswer(prefs);
    // A choice made since this read started owns the state.
    if (_consentRevision != revision ||
        AnalyticsService._deviceConsentEpoch != deviceEpoch) {
      return;
    }
    // The provisional keys of this process's acknowledged yes are its own.
    final tidying = _tidyingYesEpoch == deviceEpoch && stored == true;
    final saved = tidying ? true : answer;
    _savedRefusal = saved == false;
    if (restrictOnly && saved == true) {
      // A recovered yes is an answer, but it permits nothing in this process.
      _choice = TelemetryChoiceState.answered;
      return;
    }
    _observedConsentEpoch = deviceEpoch;
    _choice = saved == null
        ? TelemetryChoiceState.unanswered
        : TelemetryChoiceState.answered;
    if (legacy == false && !tidying) {
      // _setConsent withdraws synchronously, before any transport can act, and
      // its serial writer removes the old key only after the combined refusal
      // is acknowledged. Startup does not wait for that write.
      unawaited(
        _setConsent(false).then<void>(
          (_) {},
          // log-hygiene: ignore _persistConsent reports this; the old no stays.
          onError: (Object error, StackTrace stack) {},
        ),
      );
    } else if (!restrictOnly || _localEnabled) {
      _publishConsent(saved ?? false);
    }
  }

  /// A failed read turns reports off and infers no answer, unless a choice
  /// made since the read started owns the state.
  void _markChoiceUnreadable(int revision, int deviceEpoch) {
    if (_consentRevision != revision ||
        AnalyticsService._deviceConsentEpoch != deviceEpoch) {
      return;
    }
    _savedRefusal = false;
    _choice = TelemetryChoiceState.unreadable;
    _publishConsent(false);
  }

  /// After local recovery the read can only turn reports off. Without a good
  /// startup read reports are already off and the next launch reads again.
  Future<void> _recheckStoredConsent() async {
    final revision = _consentRevision;
    final deviceEpoch = AnalyticsService._deviceConsentEpoch;
    // A choice made since startup owns the store.
    if (revision != 0 ||
        _observedConsentEpoch != deviceEpoch ||
        _choice == TelemetryChoiceState.pending ||
        _choice == TelemetryChoiceState.unreadable) {
      return;
    }
    try {
      _applyStoredConsent(
        await _preferencesLoader(),
        revision,
        deviceEpoch,
        restrictOnly: true,
      );
    } catch (error) {
      _markChoiceUnreadable(revision, deviceEpoch);
      AppLogger.instance.event(
        LogEvents.analyticsInitializationDegraded,
        fields: {
          'phase': LogValue.token('recheck_preference'),
          'fallback': LogValue.token('disabled'),
        },
        error: error,
        localErrorDetail: true,
      );
    }
  }

  void _publishConsent(bool enabled) {
    // No event or timing from a period without permission may travel with
    // reports once they become permitted.
    if (enabled && !_hasConsent) AppLogger.instance.discardEventTrail();
    _localEnabled = enabled;
    if (!enabled) AnalyticsService._deviceConsentDenied = true;
    if (!enabled) {
      _stopUploadRetry('consent_withdrawn');
      _remoteSendBlockedUntil = null;
      _uploadRetry.failingRow = null;
      _uploadRetry.rowFailures = 0;
      _uploadRetry.failures = 0;
      _uploadRetry.attempt = 0;
      _offlineEpisodeLogged = false;
      _remoteUploadFailure = null;
      _remoteUploadFailureStartedAt = null;
      _remoteUploadEpisodeRef = null;
      _bufferReady = false;
      _bufferPersistTimer?.cancel();
      _bufferPersistTimer = null;
      _logBuffer.clear();
      _clearToolFaultState();
    }
    for (final listener in List.of(AnalyticsService._consentListeners)) {
      try {
        listener(enabled, AnalyticsService._deviceConsentEpoch);
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.analyticsInitializationDegraded,
          fields: {
            'phase': LogValue.token('consent_listener'),
            'errorRuntimeType': LogValue.errorType(error),
          },
        );
      }
    }
  }

  TelemetryOptInAttempt _optIn(Duration within) {
    final acknowledged = Completer<void>();
    final completion = _setConsent(true, acknowledged: acknowledged);
    final revision = _consentRevision;
    final deviceEpoch = AnalyticsService._deviceConsentEpoch;
    // The deadline and the acknowledgement each run in one turn, so exactly
    // one of them decides this attempt. An unknown outcome retires the attempt
    // and rewrites no stored answer.
    final deadline = Timer(within, () {
      if (acknowledged.isCompleted) return;
      if (_ownsDeviceConsent(revision, deviceEpoch)) {
        ++_consentRevision;
        _observedConsentEpoch = ++AnalyticsService._deviceConsentEpoch;
        _publishConsent(false);
      }
      acknowledged.completeError(
        TimeoutException('Telemetry consent not acknowledged', within),
      );
    });
    acknowledged.future.whenComplete(deadline.cancel).ignore();
    completion.then<void>(
      (_) {},
      // log-hygiene: ignore _persistConsent logs it; the caller receives it
      onError: (Object error, StackTrace stack) {
        if (!acknowledged.isCompleted) acknowledged.completeError(error, stack);
      },
    );
    return (
      acknowledged: acknowledged.future,
      completion: completion,
      isCurrent: () => _ownsDeviceConsent(revision, deviceEpoch),
    );
  }

  /// The serial queue holds only local writes and their tidy-up. A yes's
  /// report is sent after it, so a slow delivery never holds a later refusal.
  Future<void> _setConsent(bool enabled, {Completer<void>? acknowledged}) {
    final revision = ++_consentRevision;
    final deviceEpoch = ++AnalyticsService._deviceConsentEpoch;
    _observedConsentEpoch = deviceEpoch;
    // An opt-in also waits for acknowledged persistence before any transport
    // can resume. Older facades remain retired across a later explicit opt-in.
    _publishConsent(false);
    // A later choice retires this one at once, so a yes that has not started
    // writing never will, and a refusal after it waits for earlier answers.
    final earlierAnswers = _answerWrites();
    final answered = Completer<void>();
    var writing = !enabled;
    _answerWrites = () => writing ? answered.future : earlierAnswers;
    final previous = AnalyticsService._consentWrites;
    Future<void>? purge;
    final pending = _persistConsent(
      enabled,
      revision,
      deviceEpoch,
      previous,
      earlierAnswers,
      answered,
      () => writing = true,
      () => purge = _crashQueueCleanup?.call(prepareForOptIn: false),
      acknowledged,
    );
    // _persistConsent reports failure and returns the original failed Future.
    // However this choice ends, its entry also waits for every earlier tidy-up,
    // so no older removal can clear the guard of a later yes.
    AnalyticsService._consentWrites = pending
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.analyticsAsyncOperationTimedOut
                  : LogEvents.analyticsAsyncOperationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'analytics_consent',
                operation: 'set_consent',
                category: 'analytics',
              ),
            );
          },
        )
        .then((_) => previous);
    // Settings joins deletion, but a stalled SDK must not own the writer
    // or delay acknowledgement of a later refusal.
    if (!enabled) {
      if (acknowledged == null) return pending;
      return pending.then((_) async {
        await purge?.timeout(InteractionBudgets.storage);
      });
    }
    return pending.then((_) async {
      // A later choice owns the transports; a retired yes reports nothing.
      if (!_ownsDeviceConsent(revision, deviceEpoch)) return;
      await logEvent('analytics_enabled', level: LogLevel.info);
    });
  }

  Future<void> _persistConsent(
    bool enabled,
    int revision,
    int deviceEpoch,
    Future<void> previous,
    Future<void> earlierAnswers,
    Completer<void> answered,
    void Function() startWriting,
    void Function() onSavedRefusal,
    Completer<void>? acknowledged,
  ) async {
    try {
      // Stored false always wins, so a refusal is written beside an earlier
      // tidy-up; a yes waits for every earlier removal so none clears its guard.
      await (enabled ? previous : earlierAnswers);
      if (!_ownsDeviceConsent(revision, deviceEpoch)) {
        throw const TelemetryConsentPersistenceException();
      }
      final prefs = await _preferencesLoader();
      if (!_ownsDeviceConsent(revision, deviceEpoch)) {
        throw const TelemetryConsentPersistenceException();
      }
      _preferences = prefs;
      _bufferStore ??= SharedPreferencesTelemetryBufferStore(prefs);
      if (enabled && !_enabled) {
        // Records captured before withdrawal never revive under a later opt-in.
        await _deletePersistedBuffer(
          phase: 'consent_reenabled',
          requireSuccess: true,
        );
        if (_crashQueueCleanup case final cleanup?) {
          await cleanup(
            prepareForOptIn: true,
          ).timeout(InteractionBudgets.storage);
        } else if (androidCrashCache case final cache?) {
          await discardAndroidCrashQueue(await cache);
        }
        // Engagement may initialize after the question has been answered.
        for (final key in [
          'analytics_agent_funnel_pending',
          'analytics_agent_funnel_dimensions',
          'analytics_hermes_pair_baseline',
        ]) {
          if (prefs.containsKey(key) && !await prefs.remove(key)) {
            throw const TelemetryConsentPersistenceException();
          }
        }
        if (!_ownsDeviceConsent(revision, deviceEpoch)) {
          throw const TelemetryConsentPersistenceException();
        }
      }
      if (!await _storeAnswer(
        prefs,
        enabled,
        revision,
        deviceEpoch,
        answered,
        startWriting,
        acknowledged,
      )) {
        throw const TelemetryConsentPersistenceException();
      }
      if (!enabled) {
        onSavedRefusal();
        // Earlier tidy-ups end first, so removals stay in order.
        await previous;
        // The acknowledged combined refusal supersedes the old crash-only one
        // and any unacknowledged yes. Until then they may record a refusal.
        for (final key in [
          AnalyticsService.legacyCrashReportingPreferenceKey,
          _explicitYesKey,
          'analytics_agent_funnel_pending',
          'analytics_hermes_pair_baseline',
          _unconfirmedYesKey,
        ]) {
          if (!await prefs.remove(key)) {
            throw const TelemetryConsentPersistenceException();
          }
        }
        // A later choice waits for this tidy-up, so it may finish when retired.
        await _deletePersistedBuffer(
          phase: 'consent_withdrawn',
          requireSuccess: true,
        );
        return;
      }
      // The legacy refusal goes before the guard that also records it. A
      // later choice owns both keys, so a retired owner clears neither.
      for (final key in [
        AnalyticsService.legacyCrashReportingPreferenceKey,
        _unconfirmedYesKey,
      ]) {
        if (!_ownsDeviceConsent(revision, deviceEpoch)) return;
        if (!await prefs.remove(key)) {
          throw const TelemetryConsentPersistenceException();
        }
      }
      if (_ownsDeviceConsent(revision, deviceEpoch)) _tidyingYesEpoch = null;
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.analyticsInitializationDegraded,
        fields: {
          'phase': LogValue.token('consent_write'),
          'requestedValue': LogValue.flag(enabled),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      throw const TelemetryConsentPersistenceException();
    } finally {
      if (!answered.isCompleted) answered.complete();
    }
  }

  /// Stores and acknowledges one answer in the queue that backup capture and
  /// restore share. Every longer wait stays with the caller, outside it.
  /// Returns false for an answer that was retired or that storage refused.
  Future<bool> _storeAnswer(
    SharedPreferences prefs,
    bool enabled,
    int revision,
    int deviceEpoch,
    Completer<void> answered,
    void Function() startWriting,
    Completer<void>? acknowledged,
  ) => ThemePreferenceFormat.serialize(() async {
    // The choice may have been retired while it waited for its turn.
    if (!_ownsDeviceConsent(revision, deviceEpoch)) return false;
    startWriting();
    if (enabled) {
      // Until this yes is acknowledged the guard keeps the earlier answer,
      // read from the backing store, so a yes that lands late or never
      // answers is no answer at the next launch. A yes over a saved yes
      // changes no answer and needs no guard.
      await prefs.reload();
      final earlier = _storedAnswer(prefs);
      if (!_ownsDeviceConsent(revision, deviceEpoch)) return false;
      if (earlier != true) {
        if (!await prefs.setBool(_unconfirmedYesKey, earlier == null)) {
          return false;
        }
        // Verify the guard before either half of the new yes can land.
        await prefs.reload();
        if (!_ownsDeviceConsent(revision, deviceEpoch) ||
            prefs.getBool(_unconfirmedYesKey) != (earlier == null)) {
          return false;
        }
      }
    }
    if (!await prefs.setBool(AnalyticsService.enabledPreferenceKey, enabled)) {
      return false;
    }
    // A crash between writes leaves the guard in place. A late write cannot
    // grant permission, even if it stores both values after the deadline.
    if (enabled &&
        (!_ownsDeviceConsent(revision, deviceEpoch) ||
            !await prefs.setBool(_explicitYesKey, true))) {
      return false;
    }
    await prefs.reload();
    // One turn: ownership, the stored answer and the caller's deadline are
    // checked, then the answer takes effect. A yes's guard is cleared later.
    if (!_ownsDeviceConsent(revision, deviceEpoch) ||
        prefs.getBool(AnalyticsService.enabledPreferenceKey) != enabled ||
        enabled &&
            (prefs.getBool(_explicitYesKey) != true ||
                (acknowledged?.isCompleted ?? false))) {
      return false;
    }
    _choice = TelemetryChoiceState.answered;
    _savedRefusal = !enabled;
    if (enabled) {
      AnalyticsService._deviceConsentDenied = false;
      _publishConsent(true);
      _bufferReady = _emitRemotely && _bufferStore != null;
      _tidyingYesEpoch = deviceEpoch;
    }
    answered.complete();
    acknowledged?.complete();
    return true;
  });
}
