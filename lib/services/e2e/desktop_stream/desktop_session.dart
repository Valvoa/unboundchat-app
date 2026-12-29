// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../features/desktop_takeover/domain/desktop_viewer.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import 'desktop_live_port.dart';
import 'desktop_protocol.dart';
import 'rfb_input_gate.dart';
import 'rfb_output_gate.dart';

/// Owns one volatile viewer and fences all late crypto, transport and UI work.
final class DesktopSession extends DesktopViewer {
  DesktopSession({
    required this.target,
    required this.port,
    required this.phone,
    required this.sign,
    required this.captureGuard,
    required this.isUnlocked,
    this.operationBudget = const Duration(seconds: 20),
  }) {
    final recovery = port.recovery(target);
    _handle = recovery?.streamId;
    _mayHoldLease = recovery?.humanMayHold ?? false;
    _stateTo(DesktopViewerState.disconnected);
  }
  final DesktopHelpTarget target;
  final DesktopLivePort port;
  final HpkeRecipient phone;
  final Future<List<int>> Function(List<int>) sign;
  final DesktopCaptureGuard captureGuard;
  final bool Function() isUnlocked;
  final Duration operationBudget;
  DesktopViewerState _state = DesktopViewerState.disconnected;
  DesktopCipher? _cipher;
  DesktopInputGate? _input;
  DesktopOutputGate? _output;
  String? _handle;
  int _fence = 0;
  bool _busy = false, _disposed = false;
  DesktopCipher? _sendingCipher, _receivingCipher;
  int? _pendingGeneration;
  int _lastRequestedGeneration = 0;
  bool _mayHoldLease = false;
  Timer? _expiry;
  Future<bool>? _captureAdmission;
  Object _surfaceGeneration = Object();

  DesktopContext _context(int epoch) {
    final current = port.context(epoch);
    if (current.binding != target.binding || current.sessionEpoch != epoch) {
      throw const FormatException('scope_mismatch');
    }
    return current;
  }

  @override
  DesktopViewerState get state => _state;
  @override
  bool get biometricPromptActive {
    final live = port;
    return state == DesktopViewerState.approving &&
        live is DesktopBiometricLifecycle &&
        (live as DesktopBiometricLifecycle).biometricPromptActive;
  }

  @override
  bool get canHandBack =>
      _handle != null && _mayHoldLease && !_busy && isUnlocked();
  @override
  Object get surfaceGeneration => _surfaceGeneration;

  void _stateTo(DesktopViewerState value) {
    _state = value;
    AppLogger.instance.event(
      LogEvents.agentDesktopStateObserved,
      releaseVisible: true,
      fields: {
        'state': LogValue.token(value.name),
        'clipboard': LogValue.flag(false),
        'inputEnabled': LogValue.flag(value == DesktopViewerState.control),
        'humanMayHold': LogValue.flag(_mayHoldLease),
        'hasRecovery': LogValue.flag(_handle != null),
        'sessionEpoch': LogValue.count(_lastRequestedGeneration),
      },
    );
    if (!_disposed) notifyListeners();
  }

  void _blocked() {
    AppLogger.instance.event(
      LogEvents.agentDesktopAdmissionBlocked,
      error: StateError('desktop_admission'),
      releaseVisible: true,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.desktopAdmissionBlocked),
        'state': LogValue.token(state.name),
      },
    );
  }

  bool _current(int fence) => !_disposed && fence == _fence && isUnlocked();
  void _requireCurrent(int fence) {
    if (!_current(fence)) throw StateError('desktop_retired');
  }

  Future<void> _operation(
    String operation,
    Future<void> Function(int) work,
    DesktopViewerState loading,
  ) async {
    if (_busy || _disposed || !isUnlocked()) {
      _blocked();
      return;
    }
    _busy = true;
    final fence = ++_fence, watch = Stopwatch()..start();
    _stateTo(loading);
    AppLogger.instance.event(
      LogEvents.agentDesktopOperationStarted,
      releaseVisible: true,
      fields: {'operation': LogValue.token(operation)},
    );
    try {
      await bounded(
        work(fence),
        within: operationBudget,
        onTimeout: LogEvents.agentDesktopOperationTimedOut,
        fields: {'operation': LogValue.token(operation)},
      );
      _requireCurrent(fence);
      AppLogger.instance.event(
        LogEvents.agentDesktopOperationOk,
        releaseVisible: true,
        fields: {
          'operation': LogValue.token(operation),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      // log-hygiene: ignore _failure emits agent.desktop_operation.failed/timed_out.
    } catch (error) {
      _failure(error, operation);
      if (_current(fence)) {
        _fence++;
        _retire();
        _stateTo(
          (error is TimeoutException || error is DesktopOutcomeUnknown)
              ? DesktopViewerState.unknown
              : DesktopViewerState.failed,
        );
      }
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  void _failure(Object error, String operation) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.agentDesktopOperationTimedOut
          : error is DesktopOutcomeUnknown
          ? LogEvents.agentDesktopOperationDegraded
          : LogEvents.agentDesktopOperationFailed,
      error: error,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token(operation),
        'reason': LogValue.token(desktopFailureReason(error)),
        'errorCode': LogValue.errorCode(
          error is TimeoutException
              ? AppErrorCode.desktopOperationTimedOut
              : error is DesktopOutcomeUnknown
              ? AppErrorCode.desktopOperationUnknown
              : error is LoggableError
              ? error.errorCode
              : error is FormatException
              ? AppErrorCode.desktopProtocolRejected
              : AppErrorCode.desktopOperationFailed,
        ),
      },
    );
  }

  @override
  Future<void> open() => _operation(
    'open',
    (fence) => _exchange(fence, false),
    DesktopViewerState.connecting,
  );

  Future<void> _exchange(int fence, bool control) async {
    if (!_retire(transition: control)) {
      throw StateError('desktop_retire_unknown');
    }
    final admission = captureGuard.protect();
    _captureAdmission = admission;
    if (!await admission) throw StateError('desktop_capture_blocked');
    _requireCurrent(fence);
    final generation = await port.reserveGeneration(target.binding);
    if (generation <= _lastRequestedGeneration ||
        generation > 9007199254740991) {
      throw StateError('desktop_generation_replayed');
    }
    _lastRequestedGeneration = generation;
    _pendingGeneration = generation;
    _requireCurrent(fence);
    final encoded = await port.request(
      target: target,
      generation: generation,
      control: control,
      previousStream: _handle,
    );
    _requireCurrent(fence);
    final setup = DesktopSetup.decode(encoded, _context(generation));
    if (setup.control != control) throw StateError('desktop_mode_mismatch');
    if (setup.streamId == _handle) throw const FormatException('wrong_stream');
    DesktopCipher? cipher;
    var installed = false;
    final key = await setup.unwrap(_context(generation), phone);
    try {
      _requireCurrent(fence);
      // Only a verified setup can supply an initial recovery handle. Keep the
      // previous acknowledged alias until the replacement ack succeeds.
      _handle ??= setup.streamId;
      cipher = await DesktopCipher.create(setup, key);
      _requireCurrent(fence);
      final ack = await setup.ack(sign);
      _requireCurrent(fence);
      if (!await port.acknowledge(setup.streamId, ack)) {
        throw StateError('desktop_ack_rejected');
      }
      _requireCurrent(fence);
      setup.check(_context(generation));
      _handle = setup.streamId;
      _pendingGeneration = null;
      _cipher = cipher;
      _input = DesktopInputGate(
        () => state == DesktopViewerState.control && _current(fence)
            ? fence
            : null,
      );
      _output = DesktopOutputGate();
      installed = true;
      _surfaceGeneration = Object();
      _expiry = Timer(
        Duration(milliseconds: setup.expires - _context(generation).now),
        () => suspend(locked: false),
      );
      _stateTo(control ? DesktopViewerState.control : DesktopViewerState.watch);
    } finally {
      key.fillRange(0, key.length, 0);
      if (!installed) {
        cipher?.destroy();
        port.retire(setup.streamId);
      }
    }
  }

  @override
  Future<void> takeOver({required bool confirmed}) {
    if (!confirmed || state != DesktopViewerState.watch) {
      _blocked();
      return Future.value();
    }
    // A lost acquire response can still mean a human lease. Never auto-release.
    _mayHoldLease = true;
    return _operation(
      'takeover',
      (fence) => _exchange(fence, true),
      DesktopViewerState.approving,
    );
  }

  @override
  Future<void> handBack() {
    if (!canHandBack) {
      _blocked();
      return Future.value();
    }
    return _operation('release', (fence) async {
      _retire();
      if (!await port.release(_handle!)) throw const DesktopOutcomeUnknown();
      _requireCurrent(fence);
      _mayHoldLease = false;
      _stateTo(DesktopViewerState.disconnected);
    }, DesktopViewerState.releasing);
  }

  bool _retire({bool transition = false}) {
    var retired = true;
    void stop(void Function() action, String operation) {
      try {
        action();
      }
      // log-hygiene: ignore _failure emits agent.desktop_operation.failed/timed_out.
      catch (error) {
        _failure(error, operation);
        retired = false;
      }
    }

    final transitionPort = port;
    if (!transition && transitionPort is DesktopTransitionRetirement) {
      stop(
        (transitionPort as DesktopTransitionRetirement).cancelTransition,
        'retire_transition',
      );
    }
    final pending = _pendingGeneration;
    _pendingGeneration = null;
    if (pending != null) {
      stop(() => port.retirePending(pending), 'retire_pending');
    }
    _expiry?.cancel();
    _expiry = null;
    final cipher = _cipher;
    _cipher = null;
    if (cipher != null) {
      cipher.destroy();
      final live = port;
      stop(() {
        if (transition && live is DesktopTransitionRetirement) {
          (live as DesktopTransitionRetirement).retireForTransition(
            cipher.setup.streamId,
          );
        } else {
          live.retire(cipher.setup.streamId);
        }
      }, 'retire_live');
    }
    _input?.destroy();
    _input = null;
    _output?.destroy();
    _output = null;
    _surfaceGeneration = Object();
    return retired;
  }

  @override
  void suspend({required bool locked}) {
    if (_disposed) return;
    _fence++;
    _retire();
    _stateTo(locked ? DesktopViewerState.locked : DesktopViewerState.paused);
  }

  @override
  void close() {
    if (_disposed) return;
    _fence++;
    _retire();
    _stateTo(DesktopViewerState.disconnected);
  }

  @override
  Future<void> send(Uint8List bytes) async {
    final cipher = _cipher, fence = _fence;
    if (cipher == null || !_current(fence)) {
      _blocked();
      return;
    }
    if (identical(_sendingCipher, cipher)) {
      renderFailed(StateError('desktop_bridge_overflow'));
      return;
    }
    _sendingCipher = cipher;
    List<int>? filtered;
    try {
      filtered = _input!.feed(bytes);
      for (
        var offset = 0;
        offset < filtered.length;
        offset += desktopChunkLimit
      ) {
        _requireCurrent(fence);
        final end = (offset + desktopChunkLimit).clamp(0, filtered.length);
        final frame = await cipher.seal(
          filtered.sublist(offset, end),
          () => _context(cipher.setup.sessionEpoch),
        );
        _requireCurrent(fence);
        await bounded(
          port.write(cipher.setup.streamId, frame),
          within: operationBudget,
          onTimeout: LogEvents.agentDesktopOperationTimedOut,
        );
      }
      // log-hygiene: ignore renderFailed and _failure emit agent.desktop_operation.failed/timed_out.
    } catch (error) {
      if (_current(fence)) {
        renderFailed(error);
      } else {
        _failure(error, 'send_retired');
      }
    } finally {
      filtered?.fillRange(0, filtered.length, 0);
      bytes.fillRange(0, bytes.length, 0);
      if (identical(_sendingCipher, cipher)) _sendingCipher = null;
    }
  }

  @override
  Future<void> receive(Future<void> Function(Uint8List) paint) async {
    final cipher = _cipher, fence = _fence;
    if (cipher == null ||
        identical(_receivingCipher, cipher) ||
        !_current(fence)) {
      return;
    }
    _receivingCipher = cipher;
    try {
      while (_current(fence) && identical(_cipher, cipher)) {
        final frame = await bounded(
          port.read(cipher.setup.streamId),
          within: const Duration(seconds: 30),
          onTimeout: LogEvents.agentDesktopOperationTimedOut,
        );
        _requireCurrent(fence);
        // An authenticated live RPC pulse has no desktop frame to decrypt.
        if (frame.isEmpty) continue;
        final plain = await cipher.open(
          frame,
          () => _context(cipher.setup.sessionEpoch),
        );
        try {
          _requireCurrent(fence);
          if (cipher.closed) {
            suspend(locked: false);
            return;
          }
          final filtered = Uint8List.fromList(_output!.feed(plain));
          try {
            if (filtered.isNotEmpty) {
              await bounded(
                paint(filtered),
                within: operationBudget,
                onTimeout: LogEvents.agentDesktopOperationTimedOut,
              );
            }
          } finally {
            filtered.fillRange(0, filtered.length, 0);
          }
        } finally {
          plain.fillRange(0, plain.length, 0);
        }
      }
      // log-hygiene: ignore renderFailed and _failure emit agent.desktop_operation.failed/timed_out.
    } catch (error) {
      if (_current(fence)) {
        renderFailed(error);
      } else {
        _failure(error, 'receive_retired');
      }
    } finally {
      if (identical(_receivingCipher, cipher)) _receivingCipher = null;
    }
  }

  @override
  void renderFailed(Object error) {
    _failure(error, 'render');
    _fence++;
    _retire();
    _stateTo(
      error is TimeoutException
          ? DesktopViewerState.unknown
          : DesktopViewerState.failed,
    );
  }

  @override
  void dispose() {
    close();
    _disposed = true;
    // The widget is removed first; capture protection remains during teardown.
    runDetachedAction(
      event: LogEvents.agentDesktopOperationFailed,
      fields: {
        'operation': LogValue.token('capture_release'),
        'errorCode': LogValue.errorCode(AppErrorCode.desktopOperationFailed),
      },
      action: () async {
        try {
          await _captureAdmission;
        } finally {
          await captureGuard.release();
        }
      },
    );
    super.dispose();
  }
}

String desktopFailureReason(Object error) {
  if (error is DesktopOutcomeUnknown) return 'desktop_release_unknown';
  final message = error is FormatException
      ? error.message
      : error is StateError
      ? error.message
      : null;
  const allowed = {
    'invalid_shape',
    'invalid_encoding',
    'unsupported_version',
    'scope_mismatch',
    'wrong_phone',
    'stale_epoch',
    'stream_expired',
    'clock_skew',
    'invalid_signature',
    'invalid_wrap',
    'invalid_key',
    'stream_closed',
    'stream_busy',
    'sequence_exhausted',
    'limit_exceeded',
    'wrong_stream',
    'wrong_direction',
    'replay_rejected',
    'sequence_gap',
    'invalid_frame',
    'rfb_limit',
    'rfb_format',
    'rfb_resolution',
    'rfb_clipboard_limit',
    'rfb_unknown_message',
    'rfb_version',
    'rfb_security',
    'rfb_encoding',
    'desktop_biometric_rejected',
    'desktop_biometric_unavailable',
    'desktop_remote_rejected',
    'desktop_operation_rejected',
    'desktop_help_unavailable',
    'approval_denied',
    'stock_rpc_refused',
    'stock_lease_unconfirmed',
    'stock_release_unconfirmed',
    'desktop_reconnect_required',
    'desktop_retired',
    'desktop_retire_unknown',
    'desktop_generation_replayed',
    'desktop_capture_blocked',
    'desktop_mode_mismatch',
    'desktop_ack_rejected',
    'desktop_release_unknown',
    'desktop_bridge_overflow',
    'desktop_bridge_shape',
    'desktop_bridge_limit',
    'desktop_bridge_origin',
    'desktop_renderer_retired',
    'desktop_renderer_rejected',
    'desktop_renderer_failed',
    'desktop_renderer_start',
    'desktop_webview_load',
    'desktop_webview_gone',
  };
  return message is String && allowed.contains(message)
      ? message
      : 'unclassified';
}

/// An explicit operation completed without proof of the external effect.
final class DesktopOutcomeUnknown with LoggableError implements Exception {
  const DesktopOutcomeUnknown();
  @override
  String get errorCode => AppErrorCode.desktopOperationUnknown;
}
