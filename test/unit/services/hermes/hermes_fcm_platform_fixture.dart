// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';

/// Shares the native seam with production-shell tests without another platform double.
({HermesAndroidFcmPlatform platform, void Function(Object?) emit})
createHermesFcmPlatformFixture({
  required Future<List<Object?>> Function() pendingSignals,
}) {
  final platform = FakeHermesFcmPlatform(
    currentInstallationId: null,
    loadPending: pendingSignals,
  );
  return (platform: platform, emit: platform.emit);
}

final class FakeHermesFcmPlatform implements HermesAndroidFcmPlatform {
  FakeHermesFcmPlatform({
    required this.currentInstallationId,
    this.currentInstallationIdError,
    this.pending = const [],
    this.pendingError,
    this.loadPending,
  });

  final String? currentInstallationId;
  final Object? currentInstallationIdError;
  final List<Object?> pending;
  final Object? pendingError;
  final Future<List<Object?>> Function()? loadPending;
  final StreamController<Object?> _controller = StreamController.broadcast();
  final List<Object?> acknowledged = [];
  int listenCount = 0;
  int cancelCount = 0;
  int disposeCount = 0;

  void emit(Object? event) => _controller.add(event);

  @override
  Stream<Object?> get events => Stream<Object?>.multi((controller) {
    listenCount++;
    final subscription = _controller.stream.listen(
      controller.addSync,
      onError: controller.addErrorSync,
    );
    controller.onCancel = () async {
      cancelCount++;
      await subscription.cancel();
    };
  });

  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async {
    switch (method) {
      case 'currentInstallationId':
        final error = currentInstallationIdError;
        if (error != null) throw error;
        return currentInstallationId;
      case 'pendingSignals':
        if (loadPending case final load?) return load();
        final error = pendingError;
        if (error != null) throw error;
        return pending;
      case 'acknowledgeSignal':
        acknowledged.add(arguments);
        return null;
    }
    throw StateError('unexpected method');
  }

  @override
  Future<void> dispose() async {
    disposeCount++;
    await _controller.close();
  }
}
