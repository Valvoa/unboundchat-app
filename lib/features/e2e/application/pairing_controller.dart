// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../services/e2e/manual_pairing_clock.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

/// Public display data only. QR secrets stay inside the pairing action adapter.
final class PairingComparison {
  const PairingComparison({
    required this.sas,
    required this.fingerprint,
    required this.expires,
    this.binding,
  });
  final String sas, fingerprint;
  final DateTime expires;
  final String? binding;
}

/// Local profile label and its exact signed protocol binding.
final class PairingProfile {
  const PairingProfile({required this.binding, required this.label});
  final String binding, label;
}

/// Application seam for the sealed transport and protected protocol session.
abstract interface class PairingActions {
  Future<PairingComparison> start(String qrText, String? binding);
  Future<void> confirm();
  Future<void> cancel();
}

enum PairingStage {
  input,
  working,
  comparing,
  waiting,
  paired,
  stopped,
  expired,
  unknown,
}

/// Published display data at one controller notification boundary.
final class PairingState {
  const PairingState({
    required this.stage,
    required this.comparison,
    required this.unavailable,
    required this.failure,
  });
  final PairingStage stage;
  final PairingComparison? comparison;
  final bool unavailable;
  final PairingStage? failure;
}

/// Owns consent and cancels on leaving, expiry or application owner disposal.
final class PairingController extends Notifier<PairingState> {
  PairingController(this.createActions, {this.now, this.elapsed});
  final PairingActions Function(Ref ref) createActions;
  final DateTime Function()? now;
  final Duration Function()? elapsed;
  PairingActions get actions => _operation.actions;
  late _PairingControllerOperation _operation;
  @override
  PairingState build() {
    late final _PairingControllerOperation operation;
    operation = _PairingControllerOperation(
      createActions(ref),
      () => state = operation._snapshot(),
      now: now,
      elapsed: elapsed,
    );
    _operation = operation;
    ref.onDispose(operation._dispose);
    return operation._snapshot();
  }

  // Preserve every notification, even when display values repeat.
  @override
  bool updateShouldNotify(PairingState previous, PairingState next) => true;

  PairingStage get stage => _operation.stage;
  PairingComparison? get comparison => _operation.comparison;
  bool get unavailable => _operation.unavailable;
  PairingStage? get failure => _operation.failure;
  Future<void> start(String qrText, String? binding) =>
      _operation.start(qrText, binding);
  Future<void> confirm() => _operation.confirm();
  Future<void> cancel({bool expired = false}) =>
      _operation.cancel(expired: expired);
}

final class _PairingControllerOperation {
  _PairingControllerOperation(
    this.actions,
    this._publish, {
    DateTime Function()? now,
    Duration Function()? elapsed,
  }) : _wallNow = now ?? DateTime.now,
       _elapsed = elapsed;
  final PairingActions actions;
  final void Function() _publish;
  final DateTime Function() _wallNow;
  final Duration Function()? _elapsed;
  late final ManualPairingClock _clock;
  PairingStage stage = PairingStage.input;
  PairingComparison? comparison;
  bool unavailable = false;
  PairingStage? failure;
  Timer? _expiry;
  bool _disposed = false;
  int _generation = 0;

  // Classify before sanitization: runtime names are obfuscated in releases,
  // while the category and declared taxonomy remain stable in exported logs.
  Future<T> _operation<T>(String phase, Future<T> Function() action) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.apiHermesPairingStarted,
      fields: {'phase': LogValue.token(phase)},
    );
    try {
      final result = await action();
      AppLogger.instance.event(
        LogEvents.apiHermesPairingOk,
        fields: {
          'phase': LogValue.token(phase),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      return result;
    } catch (error) {
      final (category, code) = switch (error) {
        LoggableError(:final errorCode) when error is TimeoutException => (
          'timeout',
          errorCode,
        ),
        TimeoutException() => ('timeout', AppErrorCode.providerTimeout),
        TlsException() => ('tls', AppErrorCode.providerNetworkError),
        SocketException() => ('unreachable', AppErrorCode.providerNetworkError),
        WebSocketException(:final httpStatusCode)
            when httpStatusCode != null && httpStatusCode >= 400 =>
          ('rejected', AppErrorCode.providerInvalidRequest),
        WebSocketException() ||
        HttpException() => ('protocol', AppErrorCode.providerInvalidRequest),
        LoggableError() => ('protocol', error.errorCode),
        FormatException() => ('protocol', AppErrorCode.providerInvalidRequest),
        _ => ('unknown', AppErrorCode.asyncReadFailed),
      };
      AppLogger.instance.event(
        error is TimeoutException
            ? LogEvents.apiHermesPairingTimedOut
            : LogEvents.apiHermesPairingFailed,
        fields: {
          'phase': LogValue.token(phase),
          'failureCategory': LogValue.token(category),
          'errorCode': LogValue.errorCode(code),
          'errorRuntimeType': LogValue.errorType(error),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
        error: error,
      );
      rethrow;
    }
  }

  Future<void> start(String qrText, String? binding) async {
    if (stage != PairingStage.input) return;
    // Include the challenge wait, without freezing time on the input screen.
    _clock = ManualPairingClock(
      wallNow: () => _wallNow().millisecondsSinceEpoch,
      elapsed: _elapsed,
    );
    final generation = ++_generation;
    stage = PairingStage.working;
    _publish();
    try {
      final result = await _operation(
        'start',
        () => actions.start(qrText, binding),
      );
      if (_disposed || generation != _generation) return;
      comparison = result;
      final remaining = Duration(
        milliseconds: result.expires.millisecondsSinceEpoch - _clock.now(),
      );
      if (remaining <= Duration.zero) {
        await cancel(expired: true);
        return;
      }
      stage = PairingStage.comparing;
      _expiry = Timer(remaining, () {
        if (stage == PairingStage.waiting || stage == PairingStage.unknown) {
          // A commit may have won. Let the in-flight reconciliation settle.
          stage = PairingStage.unknown;
          AppLogger.instance.event(
            LogEvents.apiHermesReconciliationDegraded,
            fields: {
              'phase': LogValue.token('expiry'),
              'state': LogValue.token('outcome_unknown'),
              'errorCode': LogValue.errorCode(
                AppErrorCode.e2ePairingOutcomeUnknown,
              ),
            },
          );
          _publish();
        } else {
          unawaited(cancel(expired: true));
        }
      });
      _publish();
    } on TimeoutException {
      failure = PairingStage.unknown;
      await _stop(terminal: PairingStage.unknown);
    } on Object {
      unavailable = true;
      await _stop();
    }
  }

  /// Called only by the visible comparison button, never from start/challenge.
  Future<void> confirm() async {
    if (stage != PairingStage.comparing) return;
    if (comparison!.expires.millisecondsSinceEpoch <= _clock.now()) {
      await cancel(expired: true);
      return;
    }
    final generation = _generation;
    stage = PairingStage.waiting;
    _publish();
    try {
      await _operation('confirm', actions.confirm);
      if (_disposed || generation != _generation) return;
      _expiry?.cancel();
      stage = PairingStage.paired;
      _publish();
    } on TimeoutException {
      if (_disposed || generation != _generation) return;
      failure = PairingStage.unknown;
      _expiry?.cancel();
      stage = PairingStage.unknown;
      _publish();
    } on Object {
      unavailable = true;
      await _stop();
    }
  }

  Future<void> _stop({PairingStage terminal = PairingStage.stopped}) async {
    try {
      await _operation('cancel', actions.cancel);
    } on Object {
      unavailable = true;
    } finally {
      _expiry?.cancel();
      if (!_disposed) {
        stage = terminal;
        _publish();
      }
    }
  }

  Future<void> cancel({bool expired = false}) async {
    if (stage == PairingStage.paired ||
        stage == PairingStage.stopped ||
        stage == PairingStage.expired) {
      return;
    }
    ++_generation;
    _expiry?.cancel();
    try {
      await _operation('cancel', actions.cancel);
    } on Object {
      unavailable = true;
    } finally {
      if (!_disposed) {
        stage = expired ? PairingStage.expired : PairingStage.stopped;
        _publish();
      }
    }
  }

  PairingState _snapshot() => PairingState(
    stage: stage,
    comparison: comparison,
    unavailable: unavailable,
    failure: failure,
  );

  void _dispose() {
    _disposed = true;
    ++_generation;
    _expiry?.cancel();
    unawaited(cancel());
  }
}
