// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/e2e/application/add_code_controller.dart';
import 'package:unboundchat/services/e2e/add_code_joiner.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_gateway_store.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../support/add_code_app_harness.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'a timed-out receipt socket reconnects without replaying consent',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final h = _Harness();
      await h.init();
      try {
        await h.comparing();
        await h.confirmB();
        final old = h.mailbox;
        final comparison = old.sent.last;
        h.blockStatus = true;
        await _until(() => old.waiter != null);
        old.waiter!.completeError(TimeoutException('synthetic_idle_timeout'));
        old.waiter = null;
        await _until(() => !identical(h.mailbox, old));
        expect(h.mailbox.sent, isEmpty);
        expect(logs.join(), contains('state=reader_unavailable'));
        expect(logs.join(), contains('errorCode=e2e_pair_unknown'));
        expect(logs.join(), contains('state=receipt_receiver_reconnected'));
        await h.a.match();
        final reply = await h.call('pair', comparison);
        for (final frame in reply['frames']) {
          h.mailbox.deliver(protocolMap(frame));
        }
        await _until(() => h.b.view.phase == AddCodePhase.added);
        expect(h.installed, 1);
      } finally {
        await h.close();
        AppLogger.instance.clearSessionSink();
      }
    },
  );
  test(
    'failed receipt reconnect stays unknown and records its error',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final h = _Harness();
      await h.init();
      try {
        await h.comparing();
        await h.confirmB();
        final old = h.mailbox;
        h.blockStatus = true;
        h.reconnectError = StateError('synthetic_connection_failure');
        await _until(() => old.waiter != null);
        old.waiter!.completeError(TimeoutException('synthetic_idle_timeout'));
        old.waiter = null;
        await _until(
          () => logs.any(
            (line) =>
                line.contains('operation=reconcile state=unavailable') &&
                line.contains('errorRuntimeType=StateError'),
          ),
        );
        expect(h.installed, 0);
        expect(h.b.view.isTerminal, isFalse);
        expect(logs.join(), contains('errorCode=e2e_code_unavailable'));
      } finally {
        await h.close();
        AppLogger.instance.clearSessionSink();
      }
    },
  );
  for (final outcome in ['valid', 'corrupt', 'missing_consent']) {
    test('joiner consumes pushed frozen result: $outcome', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final h = _Harness();
      await h.init();
      try {
        await h.comparing();
        await h.confirmB();
        h.blockStatus = true;
        await h.a.match();
        expect(h.a.view.phase, AddCodePhase.added);
        expect(h.installed, 0);
        final reply = await h.call('pair', h.mailbox.sent.last);
        final frames = (reply['frames'] as List).map(protocolMap).toList();
        expect(frames, isNotEmpty);
        if (outcome == 'missing_consent') {
          await h.store('b', h.binding).transaction((s) async {
            s['addCode']['localConsent'] = null;
          });
        }
        if (outcome == 'corrupt') {
          frames.first['envelope']['signature'] = '00' * 64;
        }
        for (final frame in frames) {
          h.mailbox.deliver(frame);
        }
        await _until(
          () => outcome == 'valid'
              ? h.b.view.phase == AddCodePhase.added
              : logs.any(
                  (line) => line.contains(
                    outcome == 'corrupt'
                        ? 'state=reader_unavailable'
                        : 'operation=receipt state=blocked',
                  ),
                ),
        );
        expect(h.installed, outcome == 'valid' ? 1 : 0);
        if (outcome != 'valid') {
          expect(h.b.view.phase, isNot(AddCodePhase.added));
          expect(logs.join(), contains('errorCode='));
        } else {
          expect(logs.join(), contains('operation=receipt state=ok'));
        }
      } finally {
        await h.close();
        AppLogger.instance.clearSessionSink();
      }
    });
  }
}

Future<void> _until(bool Function() ready) async {
  final watch = Stopwatch()..start();
  while (!ready()) {
    if (watch.elapsed > const Duration(seconds: 5)) {
      fail('receipt not observed');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _Harness extends AddCodeAppHarness {
  late _PushMailbox mailbox;
  bool blockStatus = false;
  Object? reconnectError;
  @override
  Future<void> settle() async {
    await super.settle();
    await mailbox.tail;
  }

  @override
  Future<Map<String, dynamic>> call(
    String operation, [
    Map<String, dynamic> body = const {},
  ]) async {
    final status =
        operation == 'http' && (body['path'] as String).endsWith('/status');
    final result = status && blockStatus
        ? null
        : await super.call(operation, body);
    if (blockStatus && status) {
      return {
        'status': 200,
        'body': {
          'type': 'add_code_read_pending',
          'request_id': body['body']['request']['body']['request_id'],
        },
      };
    }
    return result!;
  }

  @override
  AddCodeJoiner joiner() => AddCodeJoiner(
    local: local,
    storeFor: (id) => store('b', id),
    keysFor: (id) => keys('b', id),
    journalFor: (id) => store('b', id, ProtocolRecord.addCodeRejection),
    relay: relay(),
    connect: (_, _) async {
      if (reconnectError != null) throw reconnectError!;
      return mailbox = _PushMailbox(this);
    },
    removeRevokedBinding: (_) async => throw StateError('unexpected_removal'),
    install: (state, provisional, url) async {
      await state.requireAddCodeAdmission(await state.readSnapshot());
      final source = await provisional.store.readSnapshot();
      await keys(
        'b',
        state.binding,
      ).store.transaction((s) async => s.addAll(source));
      await HermesE2eGatewayStore(
        identity: identity('b'),
        requireCurrent: () {},
      ).paired(state, url: url, routing: 'hosted');
      installed++;
    },
    now: () => now,
  );
}

final class _PushMailbox implements HermesMailboxSession {
  _PushMailbox(this.h);
  final _Harness h;
  final sent = <Map<String, dynamic>>[];
  final frames = <Map<String, dynamic>>[];
  Completer<Map<String, dynamic>>? waiter;
  Future<void> tail = Future.value();
  bool closed = false;
  void deliver(Map<String, dynamic> frame) {
    if (closed) return;
    final pending = waiter;
    if (pending == null) {
      frames.add(frame);
    } else {
      waiter = null;
      pending.complete(frame);
    }
  }

  @override
  void send(Map<String, dynamic> frame) {
    sent.add(frame);
    tail = tail
        .then((_) async {
          final result = await h.call('pair', frame);
          if (h.blockStatus) return;
          for (final row in result['frames']) {
            deliver(protocolMap(row));
          }
        })
        .catchError((Object error, StackTrace stack) {
          final pending = waiter;
          waiter = null;
          pending?.completeError(error, stack);
        });
  }

  @override
  Future<Map<String, dynamic>> next() {
    if (frames.isNotEmpty) return Future.value(frames.removeAt(0));
    if (closed) return Future.error(StateError('closed'));
    if (waiter != null) throw StateError('competing_reader');
    return (waiter = Completer<Map<String, dynamic>>()).future;
  }

  @override
  Future<void> close() async {
    closed = true;
    final pending = waiter;
    waiter = null;
    pending?.completeError(StateError('closed'));
    await tail;
  }

  @override
  Future<void> publish(List<int> envelope) =>
      throw StateError('unexpected_publish');
  @override
  Future<List<int>?> blob(
    String method,
    String file,
    int index, {
    List<int>? sealed,
  }) => throw StateError('unexpected_blob');
}
