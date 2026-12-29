// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Scene challenges are acknowledged only after the current lock/content frame.
/// This bridge changes snapshot visibility; it never changes app-lock policy.
final class AppLockSnapshotPrivacyBridge with WidgetsBindingObserver {
  AppLockSnapshotPrivacyBridge({
    required bool Function() isResolved,
    required Object Function() currentState,
    MethodChannel channel = const MethodChannel(
      'com.marko.unboundchat/snapshot_privacy',
    ),
    Future<void> Function()? waitForFrame,
    required void Function(Object error) reportUnavailable,
  }) : _isResolved = isResolved,
       _currentState = currentState,
       _channel = channel,
       _waitForFrame =
           waitForFrame ?? (() => WidgetsBinding.instance.endOfFrame),
       _reportUnavailable = reportUnavailable;

  final bool Function() _isResolved;
  final Object Function() _currentState;
  final MethodChannel _channel;
  final Future<void> Function() _waitForFrame;
  final void Function(Object error) _reportUnavailable;
  static final _owners = <String, AppLockSnapshotPrivacyBridge>{};
  final _requests = <String, Object>{};
  Completer<void> _changed = Completer<void>();
  AppLifecycleState? _lifecycle;
  int _epoch = 0;
  bool _disposed = false;
  bool _started = false;

  void start() {
    if (_started || _disposed) {
      throw StateError('Privacy bridge is already used');
    }
    _started = true;
    final previous = _owners[_channel.name];
    _owners[_channel.name] = this;
    previous?._signal();
    _lifecycle = WidgetsBinding.instance.lifecycleState;
    WidgetsBinding.instance.addObserver(this);
    _channel.setMethodCallHandler(_handle);
    unawaited(_announce());
  }

  Future<void> _announce() async {
    try {
      await _channel.invokeMethod<void>('ready');
      // log-hygiene: ignore the required owner reporter emits
      // settingsAppLockSnapshotBridgeUnavailable with the sanitized failure type.
    } catch (error) {
      // The native cover remains opaque. The owner reports sanitized metadata.
      _reportUnavailable(error);
    }
  }

  void settingsChanged() => _signal();

  void _signal() {
    final previous = _changed;
    _changed = Completer<void>();
    previous.complete();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_lifecycle == state) return;
    _lifecycle = state;
    _epoch++;
    _signal();
  }

  Future<Object?> _handle(MethodCall call) async {
    if (call.method != 'frameReady') throw MissingPluginException();
    final arguments = call.arguments;
    if (arguments is! Map ||
        arguments['sceneId'] is! String ||
        arguments['nonce'] is! String) {
      throw PlatformException(code: 'invalid_privacy_challenge');
    }
    final scene = arguments['sceneId'] as String;
    final nonce = arguments['nonce'] as String;
    if (scene.isEmpty ||
        scene.length > 512 ||
        nonce.isEmpty ||
        nonce.length > 128) {
      throw PlatformException(code: 'invalid_privacy_challenge');
    }
    final request = Object();
    _requests[scene] = request;
    _signal();
    final epoch = _epoch;
    bool current() =>
        !_disposed &&
        identical(_owners[_channel.name], this) &&
        _epoch == epoch &&
        identical(_requests[scene], request);
    try {
      while (current()) {
        if (_lifecycle != AppLifecycleState.resumed) return null;
        if (!_isResolved()) {
          await _changed.future;
          continue;
        }
        final state = _currentState();
        // Settings may resolve during a frame. Await a frame containing that
        // exact state; an old rendered frame cannot uncover current content.
        final rendered = await Future.any<bool>([
          _waitForFrame().then((_) => true),
          _changed.future.then((_) => false),
        ]);
        if (!current() || _lifecycle != AppLifecycleState.resumed) return null;
        if (!rendered || !_isResolved() || !identical(state, _currentState())) {
          continue;
        }
        return {'sceneId': scene, 'nonce': nonce};
      }
      return null;
    } finally {
      if (identical(_requests[scene], request)) _requests.remove(scene);
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _epoch++;
    _requests.clear();
    _signal();
    if (identical(_owners[_channel.name], this)) {
      _owners.remove(_channel.name);
      _channel.setMethodCallHandler(null);
    }
    WidgetsBinding.instance.removeObserver(this);
  }
}
