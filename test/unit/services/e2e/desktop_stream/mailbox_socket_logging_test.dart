// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/desktop_stream/desktop_mailbox_socket.dart';
import 'package:unboundchat/services/e2e/protocol/mailbox_auth.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Socket extends Stream<dynamic> implements WebSocket {
  final frames = StreamController<dynamic>();

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  StreamSubscription<dynamic> listen(
    void Function(dynamic)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => frames.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<void> close([int? code, String? reason]) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final error in <Object>[
    const SocketException('private-server-detail'),
    const HandshakeException('private-server-detail'),
  ]) {
    test(
      'chat mailbox preserves transport category ${error.runtimeType}',
      () async {
        final socket = _Socket();
        final client = HermesE2eMailbox.fromSocket(
          socket,
          Uri.parse('https://mailbox.invalid'),
          'test-binding',
          '11' * 16,
          (_) => throw StateError('unused_signer'),
          1,
          () => 0,
        );
        addTearDown(socket.frames.close);
        addTearDown(client.close);
        final waiting = expectLater(client.next(), throwsA(same(error)));
        socket.frames.addError(error);
        await waiting;
      },
    );
  }
  test(
    'chat mailbox invalid frames log protocol failure without content',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final socket = _Socket();
      final client = HermesE2eMailbox.fromSocket(
        socket,
        Uri.parse('https://mailbox.invalid'),
        'test-binding',
        '11' * 16,
        (_) => throw StateError('unused_signer'),
        1,
        () => 0,
      );
      addTearDown(socket.frames.close);
      addTearDown(client.close);
      final waiting = expectLater(client.next(), throwsFormatException);
      socket.frames.add('private-invalid-frame');
      await waiting;
      final line = logs.singleWhere(
        (line) => line.contains('event=api.hermes_live_frame.blocked'),
      );
      expect(line, contains('errorCode=provider_invalid_request'));
      expect(line, contains('errorRuntimeType=FormatException'));
      expect(logs.join(), isNot(contains('private-invalid-frame')));
    },
  );
  test('chat mailbox unexpected close logs unreachable transport', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final socket = _Socket();
    final client = HermesE2eMailbox.fromSocket(
      socket,
      Uri.parse('https://mailbox.invalid'),
      'test-binding',
      '11' * 16,
      (_) => throw StateError('unused_signer'),
      1,
      () => 0,
    );
    addTearDown(client.close);
    final waiting = expectLater(client.next(), throwsA(isA<SocketException>()));
    await socket.frames.close();
    await waiting;
    final line = logs.singleWhere(
      (line) => line.contains('event=api.hermes_live_socket.degraded'),
    );
    expect(line, contains('errorCode=async_read_failed'));
    expect(line, contains('errorRuntimeType=SocketException'));
  });
  test(
    'desktop keeps a safe mailbox clock rejection in the exported log',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final socket = _Socket();
      final client = DesktopMailboxSocket.fromSocket(socket);
      addTearDown(socket.frames.close);
      addTearDown(client.close);
      final waiting = expectLater(client.next(), throwsStateError);
      socket.frames.addError(MailboxAuthException('challenge_clock_skew'));
      await waiting;
      final line = logs.singleWhere(
        (line) => line.contains('event=agent.desktop_operation.failed'),
      );
      expect(line, contains('reason=challenge_clock_skew'));
      expect(line, contains('errorCode=hermes_mailbox_auth_rejected'));
      expect(line, contains('errorRuntimeType=ApplicationError'));
    },
  );
  for (final desktop in [false, true]) {
    for (final timeout in [false, true]) {
      test(
        '${desktop ? 'desktop' : 'chat'} socket logs stream error, timeout=$timeout',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final socket = _Socket();
          final HermesMailboxSession client = desktop
              ? DesktopMailboxSocket.fromSocket(socket)
              : HermesE2eMailbox.fromSocket(
                  socket,
                  Uri.parse('https://mailbox.invalid'),
                  'test-binding',
                  '11' * 16,
                  (_) => throw StateError('unused_signer'),
                  1,
                  () => 0,
                );
          addTearDown(socket.frames.close);
          addTearDown(client.close);
          final waiting = expectLater(
            client.next(),
            timeout
                ? throwsA(isA<TimeoutException>())
                : desktop
                ? throwsStateError
                : throwsFormatException,
          );
          socket.frames.addError(
            timeout
                ? TimeoutException('private-server-detail')
                : const FormatException('private-server-detail'),
          );
          await waiting;
          final event = desktop
              ? 'agent.desktop_operation.${timeout ? 'timed_out' : 'failed'}'
              : timeout
              ? 'api.hermes_connect.timed_out'
              : 'api.hermes_live_socket.degraded';
          expect(logs.join(), contains('event=$event'));
          expect(logs.join(), contains('errorCode='));
          expect(
            logs.join(),
            contains(
              'errorType=${timeout ? 'TimeoutException' : 'FormatException'}',
            ),
          );
          expect(logs.join(), isNot(contains('private-server-detail')));
        },
      );
    }
  }
}
