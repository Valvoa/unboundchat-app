import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../features/agent/domain/agent_browser_session.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'agent_browser_session_service.dart';
import 'in_app_webview_browser_session_engine.dart';
import 'playwright_browser_session_engine.dart';

enum BrowserEraseTrigger {
  signIn,
  signOut,
  switchAccount,
  accountDeletion,
  restartPending,
}

enum BrowserEraseEngine { inAppWebview, playwright, none }

final Provider<AgentBrowserProfileGate> agentBrowserProfileGateProvider =
    Provider<AgentBrowserProfileGate>((ref) {
      return AgentBrowserProfileGate(
        requireAdmission: () {
          final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
          if (!barrier.isCurrentGeneration(
            ref.read(localDataIdentityProvider),
            barrier.graphGeneration,
          )) {
            throw const BrowserSessionException(
              status: BrowserNavigationStatus.blocked,
              errorType: 'browser_engine_unavailable',
            );
          }
        },
        engine: () => switch (ref.read(agentBrowserSessionEngineProvider)) {
          InAppWebViewBrowserSessionEngine() => BrowserEraseEngine.inAppWebview,
          PlaywrightBrowserSessionEngine() => BrowserEraseEngine.playwright,
          _ => BrowserEraseEngine.none,
        },
        erase: () => ref
            .read(agentBrowserSessionServiceProvider)
            .forgetAgentBrowserData(),
      );
    });

/// Device-wide, content-free privacy latch for the shared native profile.
/// Caller deadlines never release the native erase's serialization lease.
class AgentBrowserProfileGate {
  AgentBrowserProfileGate({
    required Future<void> Function() erase,
    Future<SharedPreferences> Function()? preferences,
    BrowserEraseEngine Function()? engine,
    DateTime Function()? clock,
    void Function()? requireAdmission,
    this.timeout = const Duration(seconds: 5),
  }) : _erase = erase,
       _preferences = preferences ?? SharedPreferences.getInstance,
       _engine = engine ?? (() => BrowserEraseEngine.none),
       _clock = clock ?? DateTime.now,
       _requireAdmission = requireAdmission;

  static const pendingKey = 'agent_browser_erase_pending_v1';
  final Future<void> Function() _erase;
  final Future<SharedPreferences> Function() _preferences;
  final Duration timeout;
  final BrowserEraseEngine Function() _engine;
  final DateTime Function() _clock;
  final void Function()? _requireAdmission;
  final _observed = <String>{};
  Future<void> _nativeTail = Future.value();
  Future<void> _recordTail = Future.value();
  final _attempts = <String, Future<bool>>{};
  bool _ready = false;
  bool get isReady => _ready;

  Future<T> _record<T>(Future<T> Function(SharedPreferences) work) async {
    final previous = _recordTail;
    final released = Completer<void>();
    _recordTail = released.future;
    await previous;
    try {
      return await work(await _preferences());
    } finally {
      released.complete();
    }
  }

  /// Called inside the partition switch's drained admission boundary.
  Future<void> depart({
    BrowserEraseTrigger trigger = BrowserEraseTrigger.switchAccount,
  }) async {
    _ready = false;
    final generation = const Uuid().v4();
    await _record((preferences) async {
      _ready = false;
      if (!await preferences.setString(
        pendingKey,
        '$generation:${_clock().millisecondsSinceEpoch}:0',
      )) {
        throw const BrowserSessionException(
          status: BrowserNavigationStatus.failed,
          errorType: 'browser_engine_unavailable',
        );
      }
    });
    _observed.add(generation);
    _markerSet(trigger);
    await _attempt(generation);
  }

  /// Rechecks admission synchronously immediately before native dispatch.
  void requireAdmitted() {
    _requireAdmission?.call();
    if (!_ready) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.blocked,
        errorType: 'browser_engine_unavailable',
      );
    }
  }

  Future<void> requireReady() async {
    _requireAdmission?.call();
    final pending = await _record((preferences) async {
      final pending = preferences.getString(pendingKey);
      _ready = pending == null;
      return pending?.split(':').first;
    });
    _requireAdmission?.call();
    if (pending == null) return;
    if (_observed.add(pending)) _markerSet(BrowserEraseTrigger.restartPending);
    if (!await _attempt(pending)) {
      throw const BrowserSessionException(
        status: BrowserNavigationStatus.failed,
        errorType: 'browser_engine_unavailable',
      );
    }
    _requireAdmission?.call();
    // Another departure may have arrived while this erase was queued.
    if (!isReady) await requireReady();
  }

  Future<bool> _attempt(String generation) async {
    final work = _attempts.putIfAbsent(generation, () {
      final previous = _nativeTail;
      final released = Completer<void>();
      _nativeTail = released.future;
      return () async {
        await previous;
        try {
          var attempt = 1;
          int? createdAt;
          await _record((preferences) async {
            final record = preferences.getString(pendingKey)?.split(':');
            if (record == null || record.first != generation) return;
            createdAt = record.length > 1 ? int.tryParse(record[1]) : null;
            attempt =
                (record.length > 2 ? int.tryParse(record[2]) ?? 0 : 0) + 1;
            if (!await preferences.setString(
              pendingKey,
              '$generation:${createdAt ?? _clock().millisecondsSinceEpoch}:$attempt',
            )) {
              throw const BrowserSessionException(
                status: BrowserNavigationStatus.failed,
                errorType: 'browser_engine_unavailable',
              );
            }
          });
          AppLogger.instance.event(
            LogEvents.agentBrowserNativeCallStarted,
            fields: {'operation': LogValue.token('identity_departure_erasure')},
          );
          await _erase();
          await _record((preferences) async {
            if (preferences.getString(pendingKey)?.split(':').first ==
                generation) {
              if (!await preferences.remove(pendingKey)) {
                throw const BrowserSessionException(
                  status: BrowserNavigationStatus.failed,
                  errorType: 'browser_engine_unavailable',
                );
              }
              _ready = true;
              AppLogger.instance.event(
                LogEvents.agentBrowserEraseClearedOk,
                fields: {
                  'attemptCount': LogValue.count(attempt),
                  'ageBucket': LogValue.token(_ageBucket(createdAt)),
                  'engine': LogValue.name(_engine()),
                },
              );
            }
          });
          AppLogger.instance.event(
            LogEvents.agentBrowserNativeCallOk,
            fields: {'operation': LogValue.token('identity_departure_erasure')},
          );
          return true;
        } finally {
          unawaited(_attempts.remove(generation));
          released.complete();
        }
      }();
    });
    try {
      return await bounded(
        work,
        within: timeout,
        onTimeout: LogEvents.agentBrowserNativeCallTimedOut,
        reportError: _reportFailure,
      );
      // log-hygiene: ignore bounded reports every erase failure and deadline above.
    } catch (error) {
      return false;
    }
  }

  void _reportFailure(Object error, Duration elapsed) {
    final cause = switch (error) {
      TimeoutException() => 'timeout',
      BrowserSessionException(errorCode: AppErrorCode.agentBrowserTimedOut) =>
        'timeout',
      BrowserSessionException(errorType: 'browser_engine_unavailable') =>
        'engine_unavailable',
      BrowserSessionException() => 'engine_error',
      _ => 'unknown',
    };
    AppLogger.instance.event(
      cause == 'timeout'
          ? LogEvents.agentBrowserEraseTimedOut
          : LogEvents.agentBrowserEraseFailed,
      fields: {
        'causeClass': LogValue.token(cause),
        'engine': LogValue.name(_engine()),
        'elapsedMs': LogValue.elapsed(elapsed),
      },
    );
    AppLogger.instance.event(
      switch (error) {
        TimeoutException() => LogEvents.agentBrowserNativeCallTimedOut,
        BrowserSessionException(errorCode: AppErrorCode.agentBrowserTimedOut) =>
          LogEvents.agentBrowserNativeCallTimedOut,
        BrowserSessionException(
          errorCode: AppErrorCode.agentBrowserCancelled,
        ) =>
          LogEvents.agentBrowserNativeCallCancelled,
        _ => LogEvents.agentBrowserNativeCallFailed,
      },
      fields: {
        'operation': LogValue.token('identity_departure_erasure'),
        'elapsedMs': LogValue.elapsed(elapsed),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is TimeoutException
              ? AppErrorCode.agentBrowserTimedOut
              : error is LoggableError
              ? error.errorCode
              : AppErrorCode.agentBrowserFailureUnclassified,
        ),
      },
    );
  }

  void _markerSet(BrowserEraseTrigger trigger) {
    AppLogger.instance.event(
      LogEvents.agentBrowserErasePendingObserved,
      fields: {
        'trigger': LogValue.token(
          trigger == BrowserEraseTrigger.switchAccount
              ? 'switch'
              : trigger.name,
        ),
        'engine': LogValue.name(_engine()),
      },
    );
  }

  String _ageBucket(int? createdAt) {
    if (createdAt == null) return 'unknown';
    final age = _clock().millisecondsSinceEpoch - createdAt;
    if (age < const Duration(minutes: 1).inMilliseconds) return 'under_minute';
    if (age < const Duration(hours: 1).inMilliseconds) return 'under_hour';
    if (age < const Duration(days: 1).inMilliseconds) return 'under_day';
    return 'day_or_more';
  }
}
