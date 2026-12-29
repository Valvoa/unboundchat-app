// SPDX-License-Identifier: MIT
import '../../core/config/backend_build_profile.dart';

import '../logging/log_fields.dart';
import '../../core/errors/exceptions.dart';
import '../notifications/server_alert_notification.dart';
import 'dart:async';

import 'package:flutter/services.dart';

import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import 'hermes_push_signal.dart';
import 'hermes_relay_client.dart';
import 'hermes_relay_session.dart';

const hermesIosApnsChannelName = 'com.marko.unboundchat/hermes_apns';

abstract interface class HermesIosApnsPlatform {
  Stream<Object?> get events;
  Future<Object?> invokeMethod(String method, [Object? arguments]);
  Future<void> dispose();
}

/// Foreground-engine channels for the durable native journal and explicit permission action.
final class MethodChannelHermesIosApnsPlatform
    implements HermesIosApnsPlatform {
  const MethodChannelHermesIosApnsPlatform({
    MethodChannel methods = const MethodChannel(
      '$hermesIosApnsChannelName/methods',
    ),
    EventChannel events = const EventChannel(
      '$hermesIosApnsChannelName/events',
    ),
  }) : _methods = methods,
       _events = events;
  final MethodChannel _methods;
  final EventChannel _events;
  @override
  Stream<Object?> get events => _events.receiveBroadcastStream();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) =>
      _methods.invokeMethod<Object?>(method, arguments);
  @override
  Future<void> dispose() async {}
}

/// One foreground-engine subscription; native records remain owned until the
/// existing authenticated catch-up coordinator acknowledges their exact tuple.
final class HermesIosApnsBridge {
  HermesIosApnsBridge({
    this.serverAlerts,
    HermesIosApnsPlatform platform = const MethodChannelHermesIosApnsPlatform(),
  }) : _platform = platform {
    _subscription = platform.events.listen(
      _onEvent,
      onError: (Object error) {
        // Channel failures can contain platform data. They do not imply token
        // revocation or successful hint capture.
        AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      },
    );
  }
  final ServerAlertNotificationHandler? serverAlerts;
  final HermesIosApnsPlatform _platform;
  late final StreamSubscription<Object?> _subscription;
  final _signals = StreamController<HermesPushSignal>.broadcast();
  final _tokens = StreamController<HermesPushToken?>.broadcast();
  bool _disposed = false;
  Future<void>? _dispose;
  final _methodOwners = <Future<Object?>>{};
  Stream<HermesPushSignal> get signals => _signals.stream;
  Stream<HermesPushToken?> get tokenChanges => _tokens.stream;

  Future<HermesPushToken?> currentToken() async {
    _requireOpen();
    final value = await _invoke('currentToken');
    _requireOpen();
    if (value == null) return null;
    final token = _token(value);
    if (token == null) throw StateError('Invalid native APNs context');
    return token;
  }

  /// Called only by the existing explicit foreground enrollment action.
  Future<bool> requestAuthorization() async {
    _requireOpen();
    final Object? result;
    try {
      result = await _invoke('requestAuthorization');
    } on MissingPluginException {
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      return false;
    } // Older native builds keep enrollment usable.
    on PlatformException catch (error) {
      if (error.code != 'apns_authorization_unavailable') rethrow;
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      return false;
    }
    _requireOpen();
    if (result is! bool) {
      throw StateError('Invalid native APNs permission result');
    }
    return result;
  }

  Future<List<HermesPushSignal>> pendingSignals() async {
    _requireOpen();
    final value = await _invoke('pendingSignals');
    _requireOpen();
    if (value is! List<Object?> || value.length > 64) {
      throw StateError('Invalid native APNs journal');
    }
    final records = value.map(_signal).toList(growable: false);
    if (records.any((record) => record == null) ||
        records.map((record) => record!.nativeRecordNonce).toSet().length !=
            records.length) {
      throw StateError('Invalid native APNs journal');
    }
    return records.cast<HermesPushSignal>();
  }

  Future<void> acknowledge(HermesPushSignal signal) async {
    _requireOpen();
    final nonce = signal.nativeRecordNonce;
    if (nonce == null) {
      throw StateError('APNs acknowledgment has no original record');
    }
    final result = await _invoke('acknowledge', {
      ...signal.toPlatformMap(),
      'nonce': nonce,
    });
    _requireOpen();
    if (result != true) throw StateError('APNs original record changed');
  }

  Future<void> dispose() => _dispose ??= _close();
  Future<void> _close() async {
    _disposed = true;
    final owners = _methodOwners.toList(growable: false);
    final failures = <Object>[];
    final stacks = <StackTrace>[];
    Future<void> settle(Future<void> Function() action) async {
      try {
        await action();
        // log-hygiene: ignore all failures rethrown after original owners join below.
      } on Object catch (error, stack) {
        failures.add(error);
        stacks.add(stack);
      }
    }

    // Observe every captured native owner before cancellation can fail or await.
    // Cancellation failure cannot skip physical method settlement or later cleanup.
    final methods = Future.wait<void>([
      for (final owner in owners)
        settle(() async {
          await owner;
        }),
    ]);
    await settle(_subscription.cancel);
    await methods;
    await settle(() async {
      await _signals.close();
    });
    await settle(() async {
      await _tokens.close();
    });
    await settle(_platform.dispose);
    if (failures.length == 1) {
      Error.throwWithStackTrace(failures.single, stacks.single);
    }
    if (failures.isNotEmpty) {
      throw HermesIosApnsCloseFailure(failures, stacks);
    }
  }

  Future<Object?> _invoke(String method, [Object? arguments]) {
    _requireOpen();
    if (_methodOwners.length >= 64) {
      throw StateError('APNs native work budget exhausted');
    }
    final operation = Future<Object?>.sync(
      () => _platform.invokeMethod(method, arguments),
    );
    _methodOwners.add(operation);
    return operation.whenComplete(() => _methodOwners.remove(operation));
  }

  void _requireOpen() {
    if (_disposed) throw StateError('APNs bridge closed');
  }

  void _onEvent(Object? value) {
    if (!_disposed && ServerAlertSignal.fromPush(value) != null) {
      final handler = serverAlerts;
      if (handler != null) {
        unawaited(handler.handle(value));
      } else {
        AppLogger.instance.event(
          LogEvents.apiServerAlertBlocked,
          fields: {
            'operation': LogValue.token('missing_display_owner'),
            'errorRuntimeType': LogValue.errorType(
              StateError('server_alert_owner'),
            ),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
      }
      return;
    }
    if (_disposed || value is! Map<Object?, Object?>) return;
    if (value['type'] == 'unavailable' && value.length == 1) {
      _tokens.add(null);
    } else if (value['type'] == 'token' && value.length == 2) {
      final token = _token(value['token']);
      if (token != null) _tokens.add(token);
    } else if (value['type'] == 'signal' && value.length == 2) {
      final signal = _signal(value['signal']);
      if (signal != null) _signals.add(signal);
    }
  }

  static HermesPushToken? _token(Object? value) {
    if (value is! Map<Object?, Object?> ||
        value.length != 4 ||
        value['provider'] != 'apns' ||
        value['value'] is! String ||
        value['topic'] != BackendBuildProfile.selected.appleBundleId ||
        (value['environment'] != 'sandbox' &&
            value['environment'] != 'production')) {
      return null;
    }
    final token = HermesPushToken(
      HermesPushProvider.apns,
      value['value']! as String,
      environment: value['environment']! as String,
      topic: value['topic']! as String,
    );
    try {
      token.validate();
      return token;
    } on ArgumentError {
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
      return null;
    } // Invalid untrusted native DTO is refused.
  }

  static HermesPushSignal? _signal(Object? value) {
    if (value is! Map<Object?, Object?>) return null;
    final nonce = value['nonce'];
    if (nonce is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
        ).hasMatch(nonce)) {
      return null;
    }
    final map = Map<Object?, Object?>.of(value)..remove('nonce');
    final signal = HermesPushSignal.fromPlatform(map);
    if (signal == null ||
        [signal.gatewayId, signal.channelId, signal.eventId].any(
          (id) =>
              id != null && id.runes.any((rune) => rune < 32 || rune == 127),
        )) {
      return null;
    }
    return switch (signal.kind) {
      HermesPushSignalKind.resync => HermesPushSignal.resync(
        nativeRecordNonce: nonce,
      ),
      HermesPushSignalKind.wake => HermesPushSignal.wake(
        eventType: signal.eventType!,
        gatewayId: signal.gatewayId!,
        channelId: signal.channelId!,
        eventId: signal.eventId!,
        cursor: signal.cursor!,
        nativeRecordNonce: nonce,
        e2e: signal.e2e,
      ),
      HermesPushSignalKind.tap => HermesPushSignal.tap(
        eventType: signal.eventType!,
        gatewayId: signal.gatewayId!,
        channelId: signal.channelId!,
        eventId: signal.eventId!,
        cursor: signal.cursor!,
        nativeRecordNonce: nonce,
        e2e: signal.e2e,
      ),
    };
  }
}

/// Original cleanup failures remain observable after every joinable owner settles.
final class HermesIosApnsCloseFailure implements Exception {
  HermesIosApnsCloseFailure(List<Object> failures, List<StackTrace> stackTraces)
    : failures = List.unmodifiable(failures),
      stackTraces = List.unmodifiable(stackTraces);
  final List<Object> failures;
  final List<StackTrace> stackTraces;
  @override
  String toString() => 'APNs cleanup failed (${failures.length} steps)';
}

/// Supplies validated APNs context to the existing platform-neutral enrollment coordinator.
final class HermesIosApnsPushTokenSource implements HermesPushTokenSource {
  const HermesIosApnsPushTokenSource(this.bridge);
  final HermesIosApnsBridge bridge;
  @override
  Future<HermesPushToken?> currentToken() => bridge.currentToken();
  @override
  Stream<HermesPushToken?> get tokenChanges => bridge.tokenChanges;
}
