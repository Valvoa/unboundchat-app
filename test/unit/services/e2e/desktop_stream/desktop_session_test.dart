// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_live_port.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_protocol.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_session.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import 'fixtures.dart';

class Guard implements DesktopCaptureGuard {
  bool allowed = true;
  @override
  Future<bool> protect() async => allowed;
  @override
  Future<void> release() async {}
}

class Port implements DesktopLivePort {
  DesktopRecovery? savedRecovery;
  @override
  DesktopRecovery? recovery(DesktopHelpTarget target) => savedRecovery;
  int floor = 8, requests = 0, releases = 0;
  bool ackAccepted = true, released = true;
  String? failure, change;
  bool retireFails = false;
  final writes = <List<int>>[], retired = <String>[], cancelled = <int>[];
  final requestedGenerations = <int>[];
  final modes = <bool>[];
  final previousStreams = <String?>[];
  List<int>? lastSetup;
  final queuedFrames = <List<int>>[];
  Completer<List<int>>? pending;
  Completer<List<int>>? delayedRequest;
  @override
  Future<int> reserveGeneration(String binding) async => ++floor;
  @override
  DesktopContext context(int epoch) {
    final c = Map<String, dynamic>.from(vector['context'] as Map);
    c['session_epoch'] = change == 'epoch' ? epoch + 1 : epoch;
    if (change == 'membership') c['membership_epoch'] = 8;
    return DesktopContext.fromJson(c);
  }

  @override
  Future<List<int>> request({
    required DesktopHelpTarget target,
    required int generation,
    required bool control,
    required String? previousStream,
  }) async {
    requests++;
    previousStreams.add(previousStream);
    requestedGenerations.add(generation);
    modes.add(control);
    if (failure == 'request') throw StateError('desktop_request');
    if (failure == 'timeout') throw TimeoutException('desktop_timeout');
    if (delayedRequest != null) return delayedRequest!.future;
    final bytes = await makeSetup(generation, control: control);
    lastSetup = bytes;
    if (failure == 'signature') {
      final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      json['signature'] = List.filled(128, '0').join();
      return canonical(json);
    }
    return bytes;
  }

  @override
  Future<bool> acknowledge(String streamId, Map<String, dynamic> ack) async =>
      ackAccepted;
  @override
  Future<List<int>> read(String streamId) => queuedFrames.isNotEmpty
      ? Future.value(queuedFrames.removeAt(0))
      : (pending = Completer<List<int>>()).future;
  @override
  Future<void> write(String streamId, List<int> frame) async {
    if (failure == 'write') throw StateError('desktop_write');
    writes.add(List.of(frame));
  }

  @override
  void retire(String streamId) {
    retired.add(streamId);
    if (retireFails) throw StateError('retire_failed');
    final p = pending;
    pending = null;
    if (p != null && !p.isCompleted) {
      p.completeError(StateError('desktop_retired'));
    }
  }

  @override
  void retirePending(int generation) {
    cancelled.add(generation);
  }

  @override
  Future<bool> release(String recoveryHandle) async {
    releases++;
    return released;
  }
}

Future<List<int>> serverFrame(Port port, int sequence, List<int> bytes) async {
  final setup =
      jsonDecode(utf8.decode(port.lastSetup!)) as Map<String, dynamic>;
  final body = setup['body'] as Map<String, dynamic>;
  final keys = await DesktopKeys.derive(
    unhex(vector['seeds']['stream_key'] as String),
    body,
    'connector_to_phone',
  );
  try {
    final header = {
      'v': 1,
      'stream_id': body['stream_id'],
      'direction': 'connector_to_phone',
      'sequence': sequence,
      'type': 'rfb',
      'length': bytes.length,
    };
    final ct = await aesSeal(
      keys.key,
      hpkeNonce(keys.nonce, BigInt.from(sequence)),
      [...desktopDomain('frame'), ...canonical(header)],
      bytes,
    );
    return canonical({'header': header, 'ciphertext': hex(ct)});
  } finally {
    keys.destroy();
  }
}

void main() {
  late List<String> logs;
  late Port port;
  late Guard guard;
  late DesktopSession session;
  var unlocked = true;
  setUp(() async {
    unlocked = true;
    port = Port();
    guard = Guard();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    session = DesktopSession(
      target: const DesktopHelpTarget('gw-desktop-vector', 'help'),
      port: port,
      phone: await recipient(),
      sign: signPhone,
      captureGuard: guard,
      isUnlocked: () => unlocked,
    );
  });
  tearDown(() {
    session.dispose();
    AppLogger.instance.clearSessionSink();
  });

  test(
    'Watch is default; no control request without exact confirmation',
    () async {
      await session.open();
      expect(session.state, DesktopViewerState.watch);
      await session.takeOver(confirmed: false);
      expect(port.modes, [false]);
      expect(logs.join(), contains('agent.desktop_admission.blocked'));
      await session.send(
        Uint8List.fromList([
          82,
          70,
          66,
          32,
          48,
          48,
          51,
          46,
          48,
          48,
          56,
          10,
          1,
          1,
        ]),
      );
      port.writes.clear();
      await session.send(
        Uint8List.fromList([4, 1, 0, 0, 0, 0, 0, 65, 5, 1, 0, 1, 0, 1]),
      );
      expect(port.writes, isEmpty);
    },
  );
  test(
    'control rotates keys; Hand back sends explicit release after disabling input',
    () async {
      await session.open();
      final surface = session.surfaceGeneration;
      await session.takeOver(confirmed: true);
      expect(session.state, DesktopViewerState.control);
      expect(port.modes, [false, true]);
      expect(session.surfaceGeneration, isNot(same(surface)));
      expect(port.requestedGenerations, [9, 10]);
      expect(port.retired, isNotEmpty);
      await session.handBack();
      expect(port.releases, 1);
      expect(session.state, DesktopViewerState.disconnected);
      expect(logs.join(), contains('operation=release'));
    },
  );
  test(
    'background and lock clear pixels but keep the human lease; reconnect Watch',
    () async {
      await session.open();
      await session.takeOver(confirmed: true);
      final old = session.surfaceGeneration;
      session.suspend(locked: false);
      expect(session.state, DesktopViewerState.paused);
      expect(session.surfaceGeneration, isNot(same(old)));
      expect(port.releases, 0);
      await session.open();
      expect(session.state, DesktopViewerState.watch);
      expect(port.modes, [false, true, false]);
      unlocked = false;
      session.suspend(locked: true);
      expect(session.state, DesktopViewerState.locked);
      await session.open();
      expect(port.requests, 3);
      expect(logs.join(), contains('state=locked'));
    },
  );
  test('route reopen recovers Hand back without restoring input', () async {
    port.savedRecovery = const DesktopRecovery(
      '41414141414141414141414141414141',
      humanMayHold: true,
    );
    final reopened = DesktopSession(
      target: session.target,
      port: port,
      phone: await recipient(),
      sign: signPhone,
      captureGuard: guard,
      isUnlocked: () => true,
    );
    await reopened.open();
    expect(reopened.state, DesktopViewerState.watch);
    expect(reopened.canHandBack, isTrue);
    await reopened.handBack();
    expect(port.releases, 1);
    reopened.dispose();
  });
  test('closing never releases a human lease', () async {
    await session.open();
    await session.takeOver(confirmed: true);
    session.close();
    expect(port.releases, 0);
  });
  test(
    'unconfirmed release stays unknown to the user; handle can retry',
    () async {
      await session.open();
      await session.takeOver(confirmed: true);
      port.released = false;
      await session.handBack();
      expect(session.state, DesktopViewerState.unknown);
      expect(session.canHandBack, isTrue);
      expect(logs.join(), contains('reason=desktop_release_unknown'));
      port.released = true;
      await session.handBack();
      expect(port.releases, 2);
    },
  );
  for (final failure in ['capture', 'request', 'signature', 'ack', 'timeout']) {
    test('failure $failure is visible and in exported logs', () async {
      guard.allowed = failure != 'capture';
      port.ackAccepted = failure != 'ack';
      port.failure = failure;
      await session.open();
      expect(
        session.state,
        failure == 'timeout'
            ? DesktopViewerState.unknown
            : DesktopViewerState.failed,
      );
      expect(logs.join(), contains('errorCode=desktop_'));
      expect(logs.join(), contains('errorType='));
      expect(
        logs.join(),
        contains(
          failure == 'timeout'
              ? 'agent.desktop_operation.timed_out'
              : 'agent.desktop_operation.failed',
        ),
      );
      expect(port.writes, isEmpty);
    });
  }
  test(
    'failed request still spends generation; a stale late setup cannot enable pixels',
    () async {
      port.failure = 'request';
      await session.open();
      port.failure = null;
      port.delayedRequest = Completer<List<int>>();
      final opening = session.open();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      session.suspend(locked: true);
      port.delayedRequest!.complete(await makeSetup(10));
      await opening;
      expect(session.state, DesktopViewerState.locked);
      expect(port.requestedGenerations, [9, 10]);
      expect(port.cancelled, contains(10));
      expect(logs.join(), contains('reason=desktop_retired'));
    },
  );
  test(
    'read failure logs and retires; no plaintext sent to the view',
    () async {
      await session.open();
      var paints = 0;
      final reading = session.receive((_) async {
        paints++;
      });
      port.pending!.completeError(
        StateError('read_failure_with_private_content'),
      );
      await reading;
      expect(paints, 0);
      expect(session.state, DesktopViewerState.failed);
      expect(logs.join(), contains('agent.desktop_operation.failed'));
      expect(logs.join(), isNot(contains('private_content')));
    },
  );
  test(
    'write and renderer failures log codes; never keystrokes or frame bytes',
    () async {
      await session.open();
      port.failure = 'write';
      await session.send(
        Uint8List.fromList([
          82,
          70,
          66,
          32,
          48,
          48,
          51,
          46,
          48,
          48,
          56,
          10,
          1,
          1,
        ]),
      );
      expect(session.state, DesktopViewerState.failed);
      expect(logs.join(), contains('errorType=StateError'));
      session.renderFailed(StateError('secret_title_password'));
      expect(logs.join(), isNot(contains('secret_title_password')));
      expect(logs.join(), contains('operation=render'));
    },
  );
  test(
    'a replayed generation is rejected before another stock request',
    () async {
      port.failure = 'request';
      await session.open();
      port.floor = 8;
      port.failure = null;
      await session.open();
      expect(port.requests, 1);
      expect(logs.join(), contains('reason=desktop_generation_replayed'));
    },
  );
  test('an invalid signature cannot install a recovery alias', () async {
    port.failure = 'signature';
    await session.open();
    port.failure = null;
    await session.open();
    expect(port.previousStreams, [null, null]);
    expect(session.state, DesktopViewerState.watch);
  });
  test(
    'a broken writer retirement clears the view and blocks replacement',
    () async {
      await session.open();
      port.retireFails = true;
      await session.open();
      expect(session.state, DesktopViewerState.failed);
      expect(port.requests, 1);
      expect(logs.join(), contains('operation=retire_live'));
      expect(logs.join(), contains('reason=desktop_retire_unknown'));
      session.close();
    },
  );
  for (final rejection in [
    'sequence_gap',
    'replay_rejected',
    'stale_epoch',
    'invalid_frame',
  ]) {
    test(
      'live $rejection failure is diagnosed and clears the renderer',
      () async {
        await session.open();
        final version = [82, 70, 66, 32, 48, 48, 51, 46, 48, 48, 56, 10];
        final frame = await serverFrame(
          port,
          rejection == 'sequence_gap' ? 2 : 1,
          version,
        );
        if (rejection == 'replay_rejected') port.queuedFrames.add(frame);
        if (rejection == 'stale_epoch') port.change = 'membership';
        if (rejection == 'invalid_frame') {
          final f = jsonDecode(utf8.decode(frame)) as Map<String, dynamic>;
          f['ciphertext'] = List.filled(
            (f['ciphertext'] as String).length,
            '0',
          ).join();
          port.queuedFrames.add(canonical(f));
        } else {
          port.queuedFrames.add(frame);
        }
        final rendering = session.receive((_) async {});
        await rendering;
        expect(session.state, DesktopViewerState.failed);
        expect(logs.join(), contains('reason=$rejection'));
        expect(logs.join(), contains('errorCode=desktop_protocol_rejected'));
      },
    );
  }
  test('protocol rejection logs its safe reason', () async {
    await session.open();
    session.renderFailed(const FormatException('replay_rejected'));
    expect(logs.join(), contains('reason=replay_rejected'));
    final exported = AppLogger.projectSupportLogMetadata(logs.join('\n'));
    expect(exported, contains('reason=replay_rejected'));
    expect(exported, contains('state=watch'));
    expect(exported, contains('errorCode=desktop_protocol_rejected'));
    session.renderFailed(const FormatException('private_title'));
    expect(logs.join(), isNot(contains('private_title')));
  });
}
