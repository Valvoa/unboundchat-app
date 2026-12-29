// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:platform_api/platform_api.dart';
import 'unifiedpush_connector.dart';

/// FOSS registration uses the upstream connector; reception stays native.
final class FossPush implements PushLifecyclePort {
  static const _methods = MethodChannel(
    'com.marko.unboundchat/hermes_fcm/methods',
  );
  static const _events = EventChannel(
    'com.marko.unboundchat/hermes_unifiedpush/events',
  );
  Future<PlatformResult<PushRegistration>>? _inFlight;
  int _generation = 0;
  String? _unavailableMessage;
  bool _missingShown = false;

  @override
  void setUnavailableMessage(String message) => _unavailableMessage = message;

  @override
  bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  Future<PlatformResult<PushRegistration>> current() {
    if (!supported) {
      return Future.value(
        const PlatformResult.withStatus(PlatformStatus.unsupported),
      );
    }
    final active = _inFlight;
    if (active != null) return active;
    late final Future<PlatformResult<PushRegistration>> tracked;
    tracked = _register(_generation).whenComplete(() {
      if (identical(_inFlight, tracked)) _inFlight = null;
    });
    _inFlight = tracked;
    return tracked;
  }

  Future<PlatformResult<PushRegistration>> _register(int generation) async {
    // Finish a crash-interrupted unregister before choosing another distributor.
    final pending = await _methods.invokeMethod<String>('pendingPushDeparture');
    if (pending != null) await _unregister(pending);
    // Errors cross this boundary and are logged by the host's bounded owner.
    var distributor = await UnifiedPushConnector.getDistributor();
    if (generation != _generation) {
      return const PlatformResult.withStatus(PlatformStatus.cancelled);
    }
    final choices = await UnifiedPushConnector.getDistributors();
    if (generation != _generation) {
      return const PlatformResult.withStatus(PlatformStatus.cancelled);
    }
    if (distributor == null || !choices.contains(distributor)) {
      if (choices.isEmpty) {
        if (!_missingShown && _unavailableMessage != null) {
          _missingShown =
              await _methods.invokeMethod<bool>(
                'showPushUnavailable',
                _unavailableMessage,
              ) ??
              false;
        }
        return const PlatformResult.withStatus(PlatformStatus.unavailable);
      }
      _missingShown = false;
      distributor = choices.length == 1
          ? choices.single
          : await _methods.invokeMethod<String>(
              'choosePushDistributor',
              choices,
            );
      if (distributor == null || !choices.contains(distributor)) {
        return const PlatformResult.withStatus(PlatformStatus.cancelled);
      }
      if (generation != _generation) {
        return const PlatformResult.withStatus(PlatformStatus.cancelled);
      }
      await UnifiedPushConnector.saveDistributor(distributor);
    }
    if (generation != _generation) {
      return const PlatformResult.withStatus(PlatformStatus.cancelled);
    }
    final instance = await _methods.invokeMethod<String>('pushInstance');
    if (instance == null || generation != _generation) {
      return const PlatformResult.withStatus(PlatformStatus.unavailable);
    }
    await UnifiedPushConnector.register(instance: instance);
    return _registration(
      await _methods.invokeMethod('currentPushRegistration'),
    );
  }

  @override
  Stream<PlatformResult<PushRegistration>> get changes => !supported
      ? const Stream.empty()
      : _events
            .receiveBroadcastStream()
            .where((raw) => raw is Map && raw['type'] == 'unifiedpush')
            .map((raw) => _registration((raw as Map)['credential']));

  @override
  Future<void> disconnect() async {
    if (!supported) return;
    _generation++;
    _inFlight = null;
    // Fence callbacks durably before asking the distributor to unregister.
    final instance = await _methods.invokeMethod<String>('departPush');
    if (instance != null) await _unregister(instance);
  }

  Future<void> _unregister(String instance) async {
    await UnifiedPushConnector.unregister(instance);
    await _methods.invokeMethod<void>('finishPushDeparture', instance);
  }
}

PlatformResult<PushRegistration> _registration(Object? value) =>
    value is String && value.isNotEmpty
    ? PlatformResult.ok(
        PushRegistration(provider: PushProvider.unifiedPush, credential: value),
      )
    : const PlatformResult.withStatus(PlatformStatus.unavailable);
