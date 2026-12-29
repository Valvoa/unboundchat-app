// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/backend_build_profile.dart';
import '../../../core/errors/exceptions.dart';
import '../../../services/byoc/boot_pairing_coordinator.dart';
import '../../../services/byoc/boot_pairing_log.dart';
import '../../../services/byoc/boot_pairing_diagnostics.dart';
import '../../../services/byoc/byoc_models.dart';
import '../../../services/e2e/protocol/protocol.dart';
import '../../../services/e2e/manual_pairing_clock.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import 'boot_pairing_actions.dart';
import 'manual_pairing_code.dart';
import 'manual_pairing_checkpoint.dart';

/// Adapts the shared epoch clock to application/view DateTime consumers.
DateTime Function() manualPairingNow({
  DateTime Function()? wallNow,
  Duration Function()? elapsed,
}) {
  final clock = ManualPairingClock(
    wallNow: () => (wallNow ?? DateTime.now)().millisecondsSinceEpoch,
    elapsed: elapsed,
  );
  return () => DateTime.fromMillisecondsSinceEpoch(clock.now());
}

sealed class ManualPairingState {
  const ManualPairingState();
}

final class ManualPairingIdle extends ManualPairingState {
  const ManualPairingIdle();
}

final class ManualPairingReserving extends ManualPairingState {
  const ManualPairingReserving();
}

final class ManualPairingWaitingForServer extends ManualPairingState {
  const ManualPairingWaitingForServer(this.command, this.expiresAt, {this.now});
  final String command;
  final DateTime expiresAt;

  /// The owner's monotonic epoch survives view detach and reattachment.
  final DateTime Function()? now;
}

final class ManualPairingVerifying extends ManualPairingState {
  const ManualPairingVerifying();
}

final class ManualPairingPaired extends ManualPairingState {
  const ManualPairingPaired(this.binding);
  final String binding;
}

final class ManualPairingExpired extends ManualPairingState {
  const ManualPairingExpired();
}

final class ManualPairingFailed extends ManualPairingState {
  const ManualPairingFailed(this.code);
  final String code;
}

/// A bounded operation has an unknown outcome; retry remains explicit.
final class ManualPairingTimedOut extends ManualPairingState {
  const ManualPairingTimedOut(this.code);
  final String code;
}

final class ManualPairingCancelled extends ManualPairingState {
  const ManualPairingCancelled();
}

/// The view observes a partition-owned setup; route exits leave it resumable.
abstract interface class ManualPairingSession implements Listenable {
  ManualPairingState get state;
  Future<void> start();
  Future<void> cancel();
  Future<void> retry();
}

/// Account-owned resumable delivery. Only the waiting state exposes a code;
/// cancellation and retry fence old asynchronous results before they can pin.
final class ManualPairingController extends ChangeNotifier
    implements ManualPairingSession {
  ManualPairingController({
    required this.ownerForOperation,
    required BootMailboxRequest mailbox,
    required this.onPaired,
    required this.mailboxUrl,
    this.checkpoint,
    String? releaseBaseUrl,
    String? connectorVersion,
    DateTime Function()? now,
    this.reservationDeadline = const Duration(seconds: 20),
    Duration pollInterval = const Duration(seconds: 2),
  }) : _coordinator = BootPairingCoordinator.manual(
         mailbox: mailbox,
         pollInterval: pollInterval,
       ),
       _releaseBaseUrl =
           releaseBaseUrl ??
           BackendBuildProfile.selected.connectorReleaseBaseUrl,
       _connectorVersion = connectorVersion,
       _now = now ?? manualPairingNow();

  final ByocBootPairingOwner Function(String operationId) ownerForOperation;
  final Future<void> Function(ByocBootPairingOwner owner) onPaired;
  final String mailboxUrl, _releaseBaseUrl;
  final String? _connectorVersion;
  final DateTime Function() _now;
  final Duration reservationDeadline;
  final ManualPairingCheckpoint? checkpoint;
  Future<void>? _active;
  final BootPairingCoordinator _coordinator;
  @override
  ManualPairingState state = const ManualPairingIdle();
  ByocBootPairingOwner? _owner;
  String? _operationId;
  String? _verifiedBinding;
  bool _recoveringSelection = false;
  bool _disposed = false;
  int _generation = 0;
  Stopwatch _watch = Stopwatch();

  void _set(ManualPairingState value, String phase, {bool report = true}) {
    state = value;
    if (report) _log(phase);
    if (!_disposed) notifyListeners();
  }

  void _log(String phase) {
    AppLogger.instance.event(
      phase == 'cancelled'
          ? LogEvents.apiHermesPairingCancelled
          : phase == 'paired'
          ? LogEvents.apiHermesPairingOk
          : LogEvents.apiHermesPairingStarted,
      fields: {
        ...?BootPairingDiagnostics.current?.fields,
        'operation': LogValue.token('manual_pairing'),
        'phase': LogValue.token(phase),
        'mode': LogValue.token('hosted'),
        'elapsedMs': LogValue.elapsed(_watch.elapsed),
      },
    );
  }

  Map<String, LogValue> _failureFields(
    String phase,
    Object error,
    String code,
  ) => {
    ...?BootPairingDiagnostics.current?.fields,
    'operation': LogValue.token('manual_pairing'),
    'phase': LogValue.token(phase),
    'mode': LogValue.token('hosted'),
    'elapsedMs': LogValue.elapsed(_watch.elapsed),
    'errorRuntimeType': LogValue.errorType(error),
    'reason': LogValue.token(bootFailureReason(error)),
    'errorCode': LogValue.errorCode(code),
  };

  bool _timedOut(Object error) =>
      error is TimeoutException || error is ByocException && error.timedOut;

  @override
  Future<void> start() {
    if (_disposed || state is ManualPairingPaired) return Future.value();
    if (_active case final active?) return active;
    late final Future<void> active;
    active = _start().whenComplete(() {
      if (identical(_active, active)) _active = null;
    });
    return _active = active;
  }

  Future<void> _start() => BootPairingDiagnostics.run('manual', _startOwned);

  Future<void> _startOwned() async {
    final generation = ++_generation;
    bool current() => !_disposed && generation == _generation;
    _watch = Stopwatch()..start();
    var operationId = hex(randomBytes(16));
    BootPairingDiagnostics.current!.operationId = operationId;
    ByocBootPairingOwner? owner;
    Stopwatch? waitWatch;
    Duration? waitBudget;
    DateTime? expiry;
    var terminal = false;
    _set(const ManualPairingReserving(), 'reserving');
    try {
      final uri = Uri.tryParse(_releaseBaseUrl);
      // Build profiles already enforce this; fail closed for injected profiles.
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          !RegExp(
            r'^https://[A-Za-z0-9.:-]+(?:/[A-Za-z0-9._~-]+)*$',
          ).hasMatch(_releaseBaseUrl)) {
        protocolFail('invalid_shape');
      }
      final saved = await checkpoint?.read();
      if (!current()) return;
      operationId =
          saved?['operationId'] as String? ??
          (_recoveringSelection ? _operationId : null) ??
          operationId;
      _operationId = operationId;
      BootPairingDiagnostics.current!.operationId = operationId;
      owner = ownerForOperation(operationId);
      _owner = owner;
      Map<String, dynamic> input;
      if (saved?['candidateToken'] != null || _recoveringSelection) {
        final pending = await owner.pending();
        if (!current()) return;
        input = {
          ...pending,
          if (saved?['candidateToken'] != null)
            'candidate_token': saved!['candidateToken'],
        };
        _log('resuming');
        if (pending['state'] == 'paired') {
          _verifiedBinding = pending['setup']['binding'] as String;
          await onPaired(owner);
          if (!current()) return;
          await checkpoint?.clear(operationId);
          if (!current()) return;
          _set(ManualPairingPaired(_verifiedBinding!), 'paired');
          return;
        }
      } else {
        await checkpoint?.save(operationId);
        if (!current()) return;
        input = await bounded(
          _coordinator.reserveManual(
            owner,
            operationId: operationId,
            url: mailboxUrl,
          ),
          within: reservationDeadline,
          onTimeout: LogEvents.apiHermesPairingTimedOut,
          fields: {'operation': LogValue.token('manual_reserve')},
          // _startOwned reports the original failure and any deadline.
          reportError: (error, _) =>
              BootPairingDiagnostics.current!.retain(error),
        );
        if (!current()) return;
        await checkpoint?.save(
          operationId,
          candidateToken: input['candidate_token'] as String,
        );
      }
      if (!current()) return;
      final setup = protocolMap(input['setup']);
      final expiresAt = DateTime.fromMillisecondsSinceEpoch(
        setup['expires'] as int,
      );
      expiry = expiresAt;
      final selected = input['selected'] != null;
      _recoveringSelection = selected;
      final remaining = expiresAt.difference(_now());
      ManualPairingWaitingForServer? waiting;
      if (!selected) {
        if (remaining <= Duration.zero) protocolFail('pair_expired');
        final origin = Uri.parse(mailboxUrl).replace(scheme: 'https').origin;
        final code = await encodeManualPairingCode(
          origin: origin,
          operationId: operationId,
          setupHash: hex(await sha256(canonical(setup))),
          secret: input['secret'] as String,
          candidateToken: input['candidate_token'] as String,
          expires: setup['expires'] as int,
          now: _now().millisecondsSinceEpoch,
        );
        if (!current()) return;
        final versionOption = _connectorVersion == null
            ? ''
            : '--version $_connectorVersion ';
        if (_connectorVersion == null) {
          AppLogger.instance.event(LogEvents.apiManualPairCommandDegraded);
        }
        waiting = ManualPairingWaitingForServer(
          "curl -fsSL $_releaseBaseUrl/install.sh | sh -s -- $versionOption--user --pair '$code'",
          expiresAt,
          now: _now,
        );
        _set(waiting, 'waitingForServer');
      } else {
        _set(const ManualPairingVerifying(), 'verifying');
      }
      // An already signed selection can reconcile its exact receipt after
      // expiry. BootPairingActions refuses every new selection at that point.
      waitBudget = remaining > Duration.zero ? remaining : reservationDeadline;
      waitWatch = Stopwatch()..start();
      await bounded(
        _coordinator.waitForOwner(
          owner,
          'manual-$operationId',
          onVerifying: () {
            if (current() && state is! ManualPairingVerifying) {
              _set(const ManualPairingVerifying(), 'verifying');
            }
          },
          onWaiting: () {
            if (current() && waiting != null) {
              _set(waiting, 'waitingForServer');
            }
          },
          onPaired: () async {
            if (!current()) protocolFail('pair_used');
            _verifiedBinding = setup['binding'] as String;
            await onPaired(owner!);
          },
        ),
        within: waitBudget,
        onTimeout: LogEvents.apiHermesPairingTimedOut,
        fields: {'operation': LogValue.token('manual_wait')},
        // _startOwned reports the original failure and any deadline.
        reportError: (error, _) =>
            BootPairingDiagnostics.current!.retain(error),
      );
      if (current()) {
        await checkpoint?.clear(operationId);
        if (!current()) return;
        _set(ManualPairingPaired(setup['binding'] as String), 'paired');
      }
    } on Object catch (error) {
      if (!current()) {
        AppLogger.instance.event(
          LogEvents.apiHermesPairingCancelled,
          fields: _failureFields(
            'retired_result',
            error,
            bootFailureCode(error),
          ),
        );
        return;
      }
      final expired =
          _verifiedBinding == null &&
          (error is FormatException && error.message == 'pair_expired' ||
              error is TimeoutException &&
                  waitWatch != null &&
                  waitWatch.elapsed >= waitBudget! ||
              expiry != null && !_now().isBefore(expiry));
      if (expired && owner != null) {
        final preserve = await _preserveSelection(owner);
        if (!current()) return;
        _recoveringSelection = preserve;
      }
      terminal = expired && !_recoveringSelection;
      final timedOut = _timedOut(error) || expired && _recoveringSelection;
      final stateCode = terminal
          ? AppErrorCode.bootPairExpired
          : timedOut
          ? AppErrorCode.providerTimeout
          : error is LoggableError
          ? error.errorCode
          : AppErrorCode.byocUnknown;
      final loggedCode = terminal
          ? AppErrorCode.bootPairExpired
          : timedOut
          ? AppErrorCode.providerTimeout
          : error is LoggableError
          ? error.errorCode
          : bootFailureCode(error);
      AppLogger.instance.event(
        expired || timedOut
            ? LogEvents.apiHermesPairingTimedOut
            : LogEvents.apiHermesPairingFailed,
        fields: {
          ..._failureFields(
            terminal
                ? 'expired'
                : timedOut
                ? 'timedOut'
                : 'failed',
            error,
            loggedCode,
          ),
          // Repeated poll failures stay local; the terminal row keeps the count.
          if (owner case BootPairingActions(:final pollFailures))
            'pollFailures': LogValue.count(pollFailures),
        },
      );
      _set(
        terminal
            ? const ManualPairingExpired()
            : timedOut
            ? ManualPairingTimedOut(stateCode)
            : ManualPairingFailed(stateCode),
        'stopped',
        report: false,
      );
    } finally {
      if (generation == _generation && state is! ManualPairingPaired) {
        _coordinator.cancelPendingWait();
        // A disconnected app has no evidence that the user cancelled setup.
        // A selected transcript may already have committed remotely. Retain
        // receipt recovery even after the signed window has closed.
        if (terminal || checkpoint == null && !_recoveringSelection) {
          await _retire(owner, operationId: operationId);
          if (generation == _generation && _verifiedBinding == null) {
            _owner = null;
          }
        }
      }
    }
  }

  Future<bool> _preserveSelection(ByocBootPairingOwner owner) async {
    try {
      final pending = await bounded(
        owner.pending(),
        within: reservationDeadline,
        onTimeout: LogEvents.apiHermesPairingTimedOut,
        fields: {'operation': LogValue.token('manual_recovery_state')},
        // The catch below reports every failure, including the deadline.
        reportError: (error, _) =>
            BootPairingDiagnostics.current?.retain(error),
      );
      return pending['selected'] != null || pending['state'] == 'paired';
    } on Object catch (error) {
      // Only an expired, unselected authority proves there is no receipt to
      // recover. The caller records that expiry once, as timed_out/expired.
      if (error is FormatException && error.message == 'pair_expired') {
        return false;
      }
      AppLogger.instance.event(
        _timedOut(error)
            ? LogEvents.apiHermesPairingTimedOut
            : LogEvents.apiHermesPairingFailed,
        fields: _failureFields('recovery_state', error, bootFailureCode(error)),
      );
      // An unreadable record cannot authorize destructive cleanup.
      return true;
    }
  }

  Future<void> _retire(
    ByocBootPairingOwner? owner, {
    String? operationId,
    bool recover = false,
  }) async {
    try {
      // Cancel can arrive while start is still reading protected discovery.
      if (recover && owner == null) {
        final saved = await checkpoint?.read();
        if (saved != null) {
          operationId = saved['operationId'] as String;
          owner = ownerForOperation(operationId);
        }
      }
      if (owner != null) {
        await bounded(
          _coordinator.retireOwner(owner),
          within: reservationDeadline,
          onTimeout: LogEvents.apiHermesPairingTimedOut,
          fields: {'operation': LogValue.token('manual_retire')},
        );
      }
      if (operationId != null) await checkpoint?.clear(operationId);
    } on Object catch (error) {
      AppLogger.instance.event(
        _timedOut(error)
            ? LogEvents.apiHermesPairingTimedOut
            : LogEvents.apiHermesPairingFailed,
        fields: _failureFields('retire_failed', error, bootFailureCode(error)),
      );
    }
  }

  @override
  Future<void> cancel() async {
    if (_verifiedBinding != null ||
        state is ManualPairingPaired ||
        state is ManualPairingCancelled) {
      return;
    }
    ++_generation;
    _active = null;
    _coordinator.cancelPendingWait();
    final owner = _owner;
    _owner = null;
    _recoveringSelection = false;
    _set(const ManualPairingCancelled(), 'cancelled');
    await _retire(owner, operationId: _operationId, recover: true);
  }

  @override
  Future<void> retry() async {
    if (_disposed || state is ManualPairingPaired) return;
    if (_verifiedBinding != null) {
      if (state is! ManualPairingFailed && state is! ManualPairingTimedOut) {
        return;
      }
      // Enrollment is already verified and single-use. Retry only registry
      // persistence; never enroll a second connector after a partial pin.
      _set(const ManualPairingVerifying(), 'verifying');
      try {
        await bounded(
          onPaired(_owner!),
          within: reservationDeadline,
          onTimeout: LogEvents.apiHermesPairingTimedOut,
          fields: {'operation': LogValue.token('manual_pin_retry')},
        );
        if (_operationId case final id?) await checkpoint?.clear(id);
        if (!_disposed) _set(ManualPairingPaired(_verifiedBinding!), 'paired');
      } on Object catch (error) {
        final stateCode = _timedOut(error)
            ? AppErrorCode.providerTimeout
            : error is LoggableError
            ? error.errorCode
            : AppErrorCode.byocUnknown;
        final loggedCode = _timedOut(error)
            ? AppErrorCode.providerTimeout
            : error is LoggableError
            ? error.errorCode
            : bootFailureCode(error);
        AppLogger.instance.event(
          _timedOut(error)
              ? LogEvents.apiHermesPairingTimedOut
              : LogEvents.apiHermesPairingFailed,
          fields: _failureFields('pin_failed', error, loggedCode),
        );
        _set(
          _timedOut(error)
              ? ManualPairingTimedOut(stateCode)
              : ManualPairingFailed(stateCode),
          'stopped',
          report: false,
        );
      }
      return;
    }
    if (_recoveringSelection) {
      await start();
      return;
    }
    await cancel();
    await start();
  }

  @override
  void dispose() {
    _disposed = true;
    // Process/partition teardown stops this actor, never revokes a valid
    // server capability. Explicit cancel owns relay cancellation and erasure.
    ++_generation;
    _coordinator.cancelPendingWait();
    _log('detached');
    super.dispose();
  }
}
