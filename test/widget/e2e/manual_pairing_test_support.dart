// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:unboundchat/features/e2e/application/manual_pairing_controller.dart';
import 'package:unboundchat/features/e2e/application/pairing_controller.dart';

class ManualSession extends ChangeNotifier implements ManualPairingSession {
  ManualSession(this.state);

  @override
  ManualPairingState state;
  int starts = 0, cancels = 0, retries = 0;
  Future<void> Function()? onCancel;
  Future<void> Function()? onRetry;
  ManualPairingState? retryState;

  void show(ManualPairingState value) {
    state = value;
    notifyListeners();
  }

  @override
  Future<void> start() async {
    starts++;
  }

  @override
  Future<void> cancel() async {
    cancels++;
    await onCancel?.call();
  }

  @override
  Future<void> retry() async {
    retries++;
    await onRetry?.call();
    if (retryState case final value?) show(value);
  }
}

class PasteActions implements PairingActions {
  PasteActions({this.onStart});
  final VoidCallback? onStart;
  int starts = 0, cancels = 0;

  @override
  Future<PairingComparison> start(String text, String? binding) async {
    onStart?.call();
    starts++;
    return PairingComparison(
      sas: 'abcd-1234-5678',
      fingerprint: '0123456789abcdef' * 4,
      expires: DateTime(2099),
    );
  }

  @override
  Future<void> confirm() async {}

  @override
  Future<void> cancel() async {
    cancels++;
  }
}
