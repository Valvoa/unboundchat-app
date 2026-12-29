// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../features/desktop_takeover/domain/desktop_viewer.dart';
import '../../hermes/hermes_e2e_mailbox.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../protocol/protocol.dart';
import 'desktop_live_port.dart';
import 'desktop_protocol.dart';

/// One independent authenticated live connection per binding. Chat never waits
/// on this reader or writer. The only saved desktop value is a generation floor.
final class MailboxDesktopLivePort
    implements
        DesktopLivePort,
        DesktopTransitionRetirement,
        DesktopBiometricLifecycle {
  MailboxDesktopLivePort({
    required this.mailbox,
    required this.store,
    required this.keys,
    required this.phone,
    required this.pinned,
    required this.requireCurrent,
    required this.authenticate,
  });
  final HermesMailboxSession mailbox;
  final SecureProtocolStore store;
  final BindingKeys keys;
  final HpkeRecipient phone;
  final Map<String, dynamic> pinned;
  final void Function() requireCurrent;
  Future<bool> Function() authenticate;
  final _channel = hex(randomBytes(16));
  final _pending = <String, Completer<dynamic>>{};
  final _writers = <String, _StreamWriter>{};
  final _cancelled = <int>{};
  final _transitions = <String>{};
  DesktopRecovery? _recovery;
  final _setups = <String, DesktopSetup>{};
  Future<void> _tail = Future.value();
  Future<void> _sending = Future.value();
  Future<void>? _pump;
  Completer<void>? _replyWake;
  Timer? _replyTimer;
  int? _lastReplyWaitMs;
  int _replyDelayMs = 10;
  bool _closed = false, _biometricPromptActive = false;
  @override
  bool get biometricPromptActive => _biometricPromptActive;
  bool get isClosed => _closed;
  int _sent = 0, _received = 0;

  void _log(String operation, {Object? error, bool started = false}) {
    AppLogger.instance.event(
      error != null
          ? error is TimeoutException
                ? LogEvents.agentDesktopOperationTimedOut
                : LogEvents.agentDesktopOperationFailed
          : started
          ? LogEvents.agentDesktopOperationStarted
          : LogEvents.agentDesktopOperationOk,
      error: error,
      releaseVisible: true,
      fields: {
        'operation': LogValue.token(operation),
        if (error != null)
          'errorCode': LogValue.errorCode(
            error is TimeoutException
                ? AppErrorCode.desktopOperationTimedOut
                : AppErrorCode.desktopOperationFailed,
          ),
      },
    );
  }

  void _current() {
    requireCurrent();
    if (_closed) throw StateError('desktop_retired');
  }

  Future<Map<String, dynamic>> _exchange(
    Map<String, dynamic> frame, {
    bool Function()? admitted,
    void Function()? onSend,
  }) {
    final work = _tail.then((_) async {
      _current();
      if (admitted?.call() == false) throw StateError('desktop_retired');
      onSend?.call();
      mailbox.send(frame);
      final reply = await mailbox.next();
      _current();
      if (reply['type'] == 'error') throw StateError('desktop_live_refused');
      return reply;
    });
    _tail = work.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        _log('live_io', error: error);
      },
    );
    return work;
  }

  Future<void> start() async {
    _log('live_connect', started: true);
    try {
      final reply = await _exchange({
        'type': 'live_open',
        'extension': 'desktop_stream_v1',
      });
      exact(reply, ['type', 'extension']);
      if (reply['type'] != 'live_ready' ||
          reply['extension'] != 'desktop_stream_v1') {
        throw StateError('desktop_live_unavailable');
      }
      _pump = _readReplies();
      _log('live_connect');
    } catch (error) {
      _log('live_connect', error: error);
      stopLive();
      rethrow;
    }
  }

  // With no RPC in flight the relay can have no useful result for us. Suspend
  // locally instead of polling; a completed live_send wakes this reader. Empty
  // pulls during an outstanding RPC back off, independently of the chat lane.
  Future<void> _waitForReplyWork(Duration delay) async {
    final wake = Completer<void>();
    _replyWake = wake;
    final waitMs = _pending.isEmpty ? 0 : delay.inMilliseconds;
    if (_lastReplyWaitMs != waitMs) {
      _lastReplyWaitMs = waitMs;
      AppLogger.instance.event(
        LogEvents.agentDesktopStateObserved,
        releaseVisible: true,
        fields: {
          'state': LogValue.token(
            waitMs == 0 ? 'live_idle' : 'live_reply_wait',
          ),
          'pendingCount': LogValue.count(_pending.length),
          'intervalMs': LogValue.count(waitMs),
        },
      );
    }
    if (_pending.isNotEmpty) _replyTimer = Timer(delay, _wakeReplies);
    await wake.future;
  }

  void _wakeReplies() {
    _replyTimer?.cancel();
    _replyTimer = null;
    final wake = _replyWake;
    _replyWake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  Future<void> _readReplies() async {
    try {
      while (!_closed) {
        final frame = await _exchange({'type': 'live_pull'});
        exact(frame, ['type', 'packet']);
        if (frame['type'] != 'live_packet') protocolFail('invalid_shape');
        final packet = frame['packet'];
        if (packet != null) {
          _replyDelayMs = 10;
          final rpc = await _open(packet as String);
          _current();
          if (rpc['channel'] != _channel ||
              rpc['sequence'] != ++_received ||
              rpc['operation'] != 'result') {
            protocolFail('replay_rejected');
          }
          final waiter = _pending.remove(rpc['id']);
          if (waiter != null) {
            final body = protocolMap(rpc['body']);
            if (body['ok'] == true) {
              waiter.complete(body['result']);
            } else {
              final failure = desktopRpcFailure(body['code']);
              AppLogger.instance.event(
                failure.error is TimeoutException
                    ? LogEvents.agentDesktopOperationTimedOut
                    : LogEvents.agentDesktopOperationFailed,
                releaseVisible: true,
                error: failure.error,
                fields: {
                  'operation': LogValue.token('live_result'),
                  'reason': LogValue.token(failure.code),
                  'errorCode': LogValue.errorCode(
                    failure.error is TimeoutException
                        ? AppErrorCode.desktopOperationTimedOut
                        : AppErrorCode.desktopOperationFailed,
                  ),
                },
              );
              waiter.completeError(failure.error);
            }
          }
        }
        if (_closed) break;
        if (packet == null || _pending.isEmpty) {
          final delay = Duration(milliseconds: _replyDelayMs);
          if (packet == null) {
            _replyDelayMs = (_replyDelayMs * 2).clamp(10, 250);
          }
          await _waitForReplyWork(delay);
        }
      }
    }
    // log-hygiene: ignore _log emits agent.desktop_operation.failed/timed_out.
    catch (error) {
      _log('live_receive', error: error);
      stopLive();
    }
  }

  Map<String, dynamic> get _header => {
    'v': 1,
    'extension': 'desktop_stream_v1',
    'binding': store.binding,
    'epoch': pinned['body']['epoch'],
    'list_hash': pinned['hash'],
    'sender': pinned['phone']['id'],
    'recipient': pinned['body']['connector']['id'],
  };

  Future<String> _seal(Map<String, dynamic> rpc) async {
    final h = _header, plain = canonical(rpc);
    try {
      final sealed = await hpkeSeal(
        unhex(pinned['body']['connector']['enc_key'] as String),
        desktopDomain('rpc'),
        canonical(h),
        plain,
      );
      final unsigned = {
        'header': h,
        'enc': hex(sealed.enc),
        'ciphertext': hex(sealed.ct),
      };
      final signature = await keys.sign([
        ...desktopDomain('rpc-sign'),
        ...canonical(unsigned),
      ]);
      _current();
      return canonicalString({...unsigned, 'signature': hex(signature.bytes)});
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Future<Map<String, dynamic>> _open(String packet) async {
    final p = protocolMap(
      parseCanonical(protocolText(packet), maxBytes: 300000),
    );
    exact(p, ['header', 'enc', 'ciphertext', 'signature']);
    final h = protocolMap(p['header']), expected = _header;
    expected['sender'] = pinned['body']['connector']['id'];
    expected['recipient'] = pinned['phone']['id'];
    if (canonicalString(h) != canonicalString(expected)) {
      protocolFail('scope_mismatch');
    }
    requireHex(p['enc'], 32);
    requireHex(p['signature'], 64);
    final unsigned = Map<String, dynamic>.of(p)..remove('signature');
    if (!await verifySignature(
      pinned['body']['connector']['sign_key'] as String,
      [...desktopDomain('rpc-sign'), ...canonical(unsigned)],
      p['signature'] as String,
    )) {
      protocolFail('invalid_signature');
    }
    final plain = await hpkeOpen(
      phone,
      unhex(p['enc'] as String),
      desktopDomain('rpc'),
      canonical(h),
      unhex(p['ciphertext'] as String),
    );
    try {
      final rpc = protocolMap(parseCanonical(plain, maxBytes: 150000));
      exact(rpc, ['channel', 'sequence', 'id', 'operation', 'body']);
      return rpc;
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Future<dynamic> _rpc(
    String operation,
    Map<String, dynamic> body, {
    bool Function()? admitted,
  }) async {
    _current();
    // One read, one write, one retirement and a priority Hand back may overlap.
    if (_pending.length >= 4) throw StateError('desktop_busy');
    final id = hex(randomBytes(16)), waiter = Completer<dynamic>();
    // Attach the consumer before any socket failure can complete it.
    final result = bounded(
      waiter.future,
      within: const Duration(seconds: 25),
      onTimeout: LogEvents.agentDesktopOperationTimedOut,
    );
    unawaited(
      result.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          _log('live_reply', error: error);
        },
      ),
    );
    _pending[id] = waiter;
    try {
      final sending = _sending.then((_) async {
        if (admitted?.call() == false) throw StateError('desktop_retired');
        final state = await store.readSnapshot();
        if (state['listHash'] != pinned['hash'] ||
            state['activeMembership'] != null ||
            state['deviceChange'] != null) {
          protocolFail('stale_epoch');
        }
        final packet = await _seal({
          'channel': _channel,
          'sequence': _sent + 1,
          'id': id,
          'operation': operation,
          'body': body,
        });
        if (admitted?.call() == false) throw StateError('desktop_retired');
        final reply = await _exchange(
          {
            'type': 'live_send',
            'recipient': pinned['body']['connector']['id'],
            'packet': packet,
          },
          admitted: admitted,
          onSend: () => _sent++,
        );
        if (reply['type'] != 'live_sent') protocolFail('invalid_shape');
        _replyDelayMs = 10;
        _wakeReplies();
      });
      _sending = sending.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          _log('live_send', error: error);
        },
      );
      await sending;
      final value = await result;
      final after = await store.readSnapshot();
      if (after['listHash'] != pinned['hash'] ||
          after['activeMembership'] != null ||
          after['deviceChange'] != null) {
        protocolFail('stale_epoch');
      }
      _current();
      return value;
    } catch (error) {
      _log(operation, error: error);
      if (!waiter.isCompleted) waiter.completeError(error);
      // Join the registered reply even when send failed first.
      try {
        await result;
      }
      // log-hygiene: ignore _log emits agent.desktop_operation.failed/timed_out for the pending reply.
      catch (replyError) {
        _log('live_pending', error: replyError);
      }
      rethrow;
    } finally {
      _pending.remove(id);
    }
  }

  Future<DesktopHelpTarget?> currentHelp() async {
    final generation = await store.transaction((s) async {
      _current();
      final next = (s['desktopConnectionGeneration'] as int? ?? 0) + 1;
      requireInteger(next, 1);
      s['desktopConnectionGeneration'] = next;
      return next;
    });
    final helps = await _rpc('help', {'generation': generation});
    _current();
    if (helps is! List || helps.length > 50) protocolFail('invalid_shape');
    final now = DateTime.now().millisecondsSinceEpoch;
    final current = helps
        .where(
          (e) =>
              e['binding_id'] == store.binding &&
              e['phone_id'] == pinned['phone']['id'] &&
              e['tool'] == 'desktop_request_help' &&
              e['expires_at_ms'] > now &&
              e['arguments']['expires_at_ms'] > now,
        )
        .toList();
    return current.isEmpty
        ? null
        : DesktopHelpTarget(
            store.binding,
            current.last['request_id'] as String,
          );
  }

  @override
  DesktopRecovery? recovery(DesktopHelpTarget target) =>
      target.binding == store.binding ? _recovery : null;

  @override
  Future<int> reserveGeneration(String binding) => store.transaction((s) async {
    _current();
    if (binding != store.binding || s['listHash'] != pinned['hash']) {
      protocolFail('stale_epoch');
    }
    final generation = (s['desktopGeneration'] as int? ?? 0) + 1;
    requireInteger(generation, 1);
    s['desktopGeneration'] = generation;
    return generation;
  });

  @override
  DesktopContext context(int sessionEpoch) {
    _current();
    return DesktopContext(
      binding: store.binding,
      membershipEpoch: pinned['body']['epoch'] as int,
      listHash: pinned['hash'] as String,
      connector: pinned['body']['connector']['id'] as String,
      connectorSigningKey: pinned['body']['connector']['sign_key'] as String,
      phone: pinned['phone']['id'] as String,
      phoneKeyId: pinned['phone']['key_id'] as String,
      sessionEpoch: sessionEpoch,
      now: DateTime.now().millisecondsSinceEpoch,
    );
  }

  @override
  Future<List<int>> request({
    required DesktopHelpTarget target,
    required int generation,
    required bool control,
    required String? previousStream,
  }) async {
    _log(control ? 'takeover_review' : 'watch_request', started: true);
    try {
      dynamic proof;
      if (control) {
        final old = _setups[previousStream];
        if (old == null) throw StateError('desktop_biometric_rejected');
        bool approved;
        _biometricPromptActive = true;
        _log('biometric_authorize', started: true);
        try {
          approved = await authenticate();
        } catch (error) {
          if (error is TimeoutException) {
            _log('biometric_authorize', error: error);
            rethrow;
          }
          AppLogger.instance.event(
            LogEvents.agentDesktopAdmissionBlocked,
            releaseVisible: true,
            error: error,
            fields: {
              'operation': LogValue.token('biometric_authorize'),
              'reason': LogValue.token('desktop_biometric_unavailable'),
              'errorCode': LogValue.errorCode(
                AppErrorCode.desktopAdmissionBlocked,
              ),
            },
          );
          throw StateError('desktop_biometric_unavailable');
        } finally {
          _biometricPromptActive = false;
          AppLogger.instance.event(
            LogEvents.agentDesktopStateObserved,
            releaseVisible: true,
            fields: {
              'state': LogValue.token('biometric_idle'),
              'inputEnabled': LogValue.flag(false),
            },
          );
        }
        if (!approved) throw StateError('desktop_biometric_rejected');
        _current();
        if (_cancelled.contains(generation)) {
          throw StateError('desktop_retired');
        }
        final review = {
          'binding': target.binding,
          'phone': pinned['phone']['id'],
          'stream_id': previousStream,
          'session_epoch': generation,
          'membership_epoch': pinned['body']['epoch'],
          'list_hash': pinned['hash'],
          'expires': old.expires,
          'operation': 'take_over',
          'tier': 3,
          'biometric': true,
        };
        final now = DateTime.now().millisecondsSinceEpoch;
        final body = {
          'review': review,
          'approved_at': now,
          'expires_at': now + 30000,
        };
        proof = {
          'body': body,
          'signature': hex(
            (await keys.sign([
              ...desktopDomain('takeover'),
              ...canonical(body),
            ])).bytes,
          ),
        };
      }
      if (_cancelled.contains(generation)) throw StateError('desktop_retired');
      final encoded = canonical(
        await _rpc('request', {
          'help': target.helpId,
          'generation': generation,
          'control': control,
          'previous': previousStream,
          'proof': proof,
        }, admitted: () => !_cancelled.contains(generation)),
      );
      final setup = DesktopSetup.decode(encoded, context(generation));
      if (_cancelled.contains(generation)) {
        retire(setup.streamId);
        runDetachedAction(
          event: LogEvents.agentDesktopOperationFailed,
          fields: {
            'operation': LogValue.token('retire_late_setup'),
            'errorCode': LogValue.errorCode(
              AppErrorCode.desktopOperationFailed,
            ),
          },
          action: () async {
            await _rpc('retire', {'stream': setup.streamId});
          },
        );
        throw StateError('desktop_retired');
      }
      _setups.clear();
      _setups[setup.streamId] = setup;
      _writers[setup.streamId] = _StreamWriter();
      // Stock owns one viewer on this authenticated phone connection. A new
      // help request reuses its recovery capability, never its input rights.
      _recovery = DesktopRecovery(
        setup.streamId,
        humanMayHold: control || (_recovery?.humanMayHold ?? false),
      );
      _log(control ? 'takeover_review' : 'watch_request');
      return encoded;
    } catch (error) {
      _log(control ? 'takeover_review' : 'watch_request', error: error);
      rethrow;
    }
  }

  @override
  Future<bool> acknowledge(String streamId, Map<String, dynamic> ack) async {
    final accepted =
        await _rpc(
          'ack',
          {'stream': streamId, 'ack': ack},
          admitted: () {
            final setup = _setups[streamId], writer = _writers[streamId];
            return setup != null &&
                writer != null &&
                !writer.retired &&
                !_cancelled.contains(setup.sessionEpoch);
          },
        ) ==
        true;
    if (accepted) _transitions.clear();
    return accepted;
  }

  @override
  Future<List<int>> read(String streamId) async {
    final writer = _writers[streamId];
    if (writer == null || writer.stopped) throw StateError('desktop_retired');
    final result = await Future.any<dynamic>([
      _rpc('read', {'stream': streamId}, admitted: () => !writer.retired),
      writer.done.future.then<dynamic>(
        (_) => throw StateError('desktop_retired'),
      ),
    ]);
    if (writer.stopped) throw StateError('desktop_retired');
    if (result == null) throw StateError('desktop_link_lost');
    if (result is Map && result.length == 1 && result['idle'] == true) {
      // Only the signed, pinned RPC peer can issue this local read pulse.
      return const [];
    }
    return canonical(result);
  }

  @override
  Future<void> write(String streamId, List<int> frame) async {
    final writer = _writers[streamId];
    if (writer == null || writer.stopped) throw StateError('desktop_retired');
    if (writer.queue != null || frame.length > 150000) {
      throw StateError('desktop_bridge_overflow');
    }
    writer.queue = List<int>.of(frame);
    writer.pendingBody = {
      'stream': streamId,
      'frame': parseCanonical(writer.queue!),
    };
    try {
      _current();
      if (writer.stopped) throw StateError('desktop_retired');
      await Future.any<dynamic>([
        _rpc('write', writer.pendingBody!, admitted: () => !writer.retired),
        writer.done.future.then<dynamic>(
          (_) => throw StateError('desktop_retired'),
        ),
      ]);
    } finally {
      writer.stopLive();
      if (!writer.retired) writer.stopped = false;
    }
  }

  @override
  void retire(String streamId) {
    _writers.remove(streamId)?.retire();
    _transitions.remove(streamId);
    runDetachedAction(
      event: LogEvents.agentDesktopOperationFailed,
      fields: {
        'operation': LogValue.token('retire_stock'),
        'errorCode': LogValue.errorCode(AppErrorCode.desktopOperationFailed),
      },
      action: () async {
        if (!_closed) await _rpc('retire', {'stream': streamId});
      },
    );
    _log('live_retire');
  }

  @override
  void retireForTransition(String streamId) {
    _writers.remove(streamId)?.retire();
    _transitions.add(streamId);
    _log('live_transition_retire');
  }

  @override
  void cancelTransition() {
    for (final stream in _transitions.toList()) {
      retire(stream);
    }
  }

  @override
  void retirePending(int generation) {
    _cancelled.add(generation);
    cancelTransition();
    _log('live_retire_pending');
  }

  @override
  Future<bool> release(String recoveryHandle) async {
    final released = await _rpc('release', {'stream': recoveryHandle}) == true;
    final recovery = _recovery;
    if (released && recovery != null) {
      _recovery = DesktopRecovery(recovery.streamId, humanMayHold: false);
    }
    return released;
  }

  void stopLive() {
    if (_closed) return;
    _closed = true;
    _wakeReplies();
    for (final writer in _writers.values) {
      writer.retire();
    }
    _writers.clear();
    _setups.clear();
    _recovery = null;
    _cancelled.clear();
    _transitions.clear();
    for (final waiter in _pending.values) {
      if (!waiter.isCompleted) {
        waiter.completeError(StateError('desktop_retired'));
      }
    }
    _pending.clear();
    runDetachedAction(
      event: LogEvents.agentDesktopOperationFailed,
      fields: {
        'operation': LogValue.token('live_cleanup'),
        'errorCode': LogValue.errorCode(AppErrorCode.desktopOperationFailed),
      },
      action: mailbox.close,
    );
    _log('live_stop');
  }

  Future<void> close() async {
    stopLive();
    await _pump;
    await _tail;
  }
}

final class _StreamWriter {
  List<int>? queue;
  Map<String, dynamic>? pendingBody;
  final done = Completer<void>();
  bool stopped = false, retired = false;
  void stopLive() {
    stopped = true;
    queue?.fillRange(0, queue!.length, 0);
    queue = null;
    pendingBody?.clear();
    pendingBody = null;
  }

  void retire() {
    if (!done.isCompleted) done.complete();
    retired = true;
    stopLive();
  }
}

/// Remote codes are finite metadata. A timeout must retain its unknown outcome;
/// arbitrary server text never enters an exception or a support log.
({Object error, String code}) desktopRpcFailure(Object? value) {
  const codes = {
    'desktop_help_unavailable',
    'stale_epoch',
    'wrong_stream',
    'approval_denied',
    'stock_rpc_refused',
    'stock_lease_unconfirmed',
    'stock_release_unconfirmed',
    'desktop_not_ready',
    'desktop_busy',
    'desktop_reconnect_required',
    'invalid_signature',
    'invalid_shape',
    'stream_expired',
    'wrong_phone',
    'replay_rejected',
    'stock_timeout_unknown',
    'stock_link_lost',
  };
  final code = codes.contains(value)
      ? value as String
      : 'desktop_operation_rejected';
  return (
    error: code == 'stock_timeout_unknown'
        ? TimeoutException(code)
        : StateError(code),
    code: code,
  );
}
