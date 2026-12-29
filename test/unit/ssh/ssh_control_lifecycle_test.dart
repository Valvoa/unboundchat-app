// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/features/ssh/data/ssh_control_service.dart';
import 'package:unboundchat/features/ssh/domain/ssh_target_definition.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Authority extends Mock implements SshActionAuthority {}

class _Client extends Mock implements SSHClient {}

class _Socket extends Mock implements SSHSocket {}

class _Shell extends Mock implements SSHSession {}

class _Sftp extends Mock implements SftpClient {}

class _Channel extends Mock implements SSHForwardChannel {}

class _DynamicForward extends Mock implements SSHDynamicForward {}

SshAuthorizedTarget _authorized({
  String grant = 'grant',
  String label = 'Host',
  String host = 'host.example',
  String credential = 'PRIVATE_SECRET',
}) => SshAuthorizedTarget(
  SshTargetDefinition(
    id: '6d37744d-f847-49e9-81d6-ed35be93166e',
    label: label,
    host: host,
    port: 22,
    username: 'runner',
    authentication: 'password',
    hostKeyType: 'ssh-ed25519',
    hostKeyFingerprint: 'SHA256:${'A' * 43}',
  ),
  credential,
  grantId: grant,
);

void main() {
  setUpAll(() {
    registerFallbackValue(Uint8List(0));
    registerFallbackValue(const SSHDynamicForwardOptions());
  });
  late _Authority authority;
  late _Client client;
  late _Socket transport;
  late _Shell shell;
  late StreamController<String> revocations;
  late StreamController<Uint8List> stdout;
  late StreamController<Uint8List> stderr;
  late Completer<void> done;
  late SshControlService control;
  late SshAuthorizedTarget current;
  late List<String> logs;

  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    authority = _Authority();
    client = _Client();
    shell = _Shell();
    revocations = StreamController<String>.broadcast();
    stdout = StreamController<Uint8List>();
    stderr = StreamController<Uint8List>();
    done = Completer<void>();
    current = _authorized();
    when(() => authority.revokedTargets).thenAnswer((_) => revocations.stream);
    when(
      () => authority.authorize(any(), any()),
    ).thenAnswer((_) async => current);
    when(() => client.close()).thenAnswer((_) async {});
    transport = _Socket();
    when(() => client.socket).thenReturn(transport);
    when(() => client.shell()).thenAnswer((_) async => shell);
    when(() => shell.stdout).thenAnswer((_) => stdout.stream);
    when(() => shell.stderr).thenAnswer((_) => stderr.stream);
    when(() => shell.done).thenAnswer((_) => done.future);
    control = SshControlService(
      authority,
      connect: (_) async => client,
      heartbeatInterval: const Duration(milliseconds: 25),
      sftpTimeout: const Duration(milliseconds: 20),
      cleanupTimeout: const Duration(milliseconds: 20),
      terminalRetention: const Duration(milliseconds: 200),
    );
  });
  tearDown(() async {
    await control.dispose();
    await revocations.close();
    // Streams may never have been listened to in SFTP/forward tests.
    unawaited(stdout.close());
    unawaited(stderr.close());
    AppLogger.instance.clearSessionSink();
  });

  test('replacement grant closes old transport on heartbeat', () async {
    final id = await control.openShell(1, current.target.id);
    current = _authorized(grant: 'replacement');
    await Future<void>.delayed(const Duration(milliseconds: 90));
    verify(() => client.close()).called(1);
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    expect(logs.join(), contains('ssh_authorization_changed'));
    expect(logs.join(), isNot(contains('PRIVATE_SECRET')));
  });

  test('action rejects changed connection before next heartbeat', () async {
    final id = await control.openShell(1, current.target.id);
    current = _authorized(host: 'replacement.example');
    await expectLater(
      control.writeShell(1, id, 'input'),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    verifyNever(() => shell.write(any()));
    verify(() => client.close()).called(1);
    expect(logs.join(), contains('ssh_authorization_changed'));
  });

  test('label edits and ordinary renewal preserve live shell', () async {
    final id = await control.openShell(1, current.target.id);
    current = _authorized(label: 'Renamed');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect((await control.readShell(1, id)).$1, isEmpty);
    verifyNever(() => client.close());
  });

  test(
    'stalled SFTP cleanup preserves timeout and releases all slots',
    () async {
      final sftp = _Sftp();
      when(() => client.sftp()).thenAnswer((_) async => sftp);
      when(() => sftp.mkdir(any())).thenAnswer((_) => Completer<void>().future);
      when(() => sftp.close()).thenAnswer((_) => Completer<void>().future);
      for (var i = 0; i < 5; i++) {
        await expectLater(
          control.mutateRemoteFile(
            1,
            current.target.id,
            operation: 'mkdir',
            path: '/private',
          ),
          throwsA(isA<TimeoutException>()),
        );
      }
      verify(() => client.close()).called(5);
      verify(() => transport.destroy()).called(5);
      expect(logs.join(), contains('event=agent.ssh_execution.timed_out'));
      expect(logs.join(), contains('ssh_sftp_cleanup'));
      expect(logs.join(), isNot(contains('/private')));
    },
  );

  test(
    'SFTP transport flush has a deadline and forces socket destruction',
    () async {
      final sftp = _Sftp();
      when(() => client.sftp()).thenAnswer((_) async => sftp);
      when(() => sftp.mkdir(any())).thenAnswer((_) async {});
      when(() => sftp.close()).thenAnswer((_) async {});
      when(() => client.close()).thenAnswer((_) => Completer<void>().future);
      await control.mutateRemoteFile(
        1,
        current.target.id,
        operation: 'mkdir',
        path: '/private',
      );
      verify(() => transport.destroy()).called(1);
      expect(logs.join(), contains('ssh_transport_cleanup'));
      expect(
        logs.join(),
        contains('event=performance.bounded_operation.timed_out'),
      );
    },
  );

  test('revocation retires a shell without a false drain timeout', () async {
    final id = await control.openShell(1, current.target.id);
    revocations.add(current.target.id);
    await Future<void>.delayed(const Duration(milliseconds: 70));
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    expect(logs.join(), isNot(contains('ssh_shell_drain')));
    verify(() => transport.destroy()).called(1);
  });

  test('shell completion errors are logged and transport is closed', () async {
    final id = await control.openShell(1, current.target.id);
    done.completeError(const SocketException('PRIVATE_COMPLETION'));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    expect(logs.join(), contains('ssh_shell_completion'));
    expect(logs.join(), isNot(contains('PRIVATE_COMPLETION')));
    verify(() => transport.destroy()).called(1);
  });

  test('stalled final shell streams have a logged drain deadline', () async {
    final id = await control.openShell(1, current.target.id);
    done.complete();
    await Future<void>.delayed(const Duration(milliseconds: 70));
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    expect(logs.join(), contains('ssh_shell_drain'));
    expect(
      logs.join(),
      contains('event=performance.bounded_operation.timed_out'),
    );
    verify(() => transport.destroy()).called(1);
  });

  test(
    'replacement grant destroys transport even when forward cleanup stalls',
    () async {
      final forwardHandle = _DynamicForward();
      when(() => forwardHandle.port).thenReturn(9000);
      when(
        () => forwardHandle.close(),
      ).thenAnswer((_) => Completer<void>().future);
      when(
        () => client.forwardDynamic(
          bindHost: any(named: 'bindHost'),
          bindPort: any(named: 'bindPort'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async => forwardHandle);
      final forward = await control.startForward(
        conversationId: 1,
        targetId: current.target.id,
        mode: 'dynamic',
      );
      current = _authorized(grant: 'replacement');
      await expectLater(
        control.readShell(1, forward.id),
        throwsA(isA<SshAuthorizationUnavailable>()),
      );
      verify(() => transport.destroy()).called(1);
      expect(logs.join(), contains('ssh_session_cleanup'));
      expect(
        logs.join(),
        contains('event=performance.bounded_operation.timed_out'),
      );
    },
  );

  Future<String> finishShell() async {
    final id = await control.openShell(1, current.target.id);
    done.complete();
    // dartssh2 documents that output can arrive after session.done.
    stdout.add(Uint8List.fromList(utf8.encode('final result')));
    await stdout.close();
    await stderr.close();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    return id;
  }

  test('completed shell drains final output and consumes it once', () async {
    final id = await finishShell();
    verify(() => client.close()).called(1);
    expect((await control.readShell(1, id)).$1, 'final result');
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
  });

  test(
    'terminal output expires and revocation purges it immediately',
    () async {
      final id = await finishShell();
      revocations.add(current.target.id);
      await Future<void>.delayed(Duration.zero);
      await expectLater(
        control.readShell(1, id),
        throwsA(isA<SshAuthorizationUnavailable>()),
      );
    },
  );

  test('terminal output cannot cross a replacement grant', () async {
    final id = await finishShell();
    current = _authorized(grant: 'replacement');
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
    expect(logs.join(), contains('ssh_authorization_changed'));
  });

  test('unconsumed terminal output expires', () async {
    final id = await finishShell();
    await Future<void>.delayed(const Duration(milliseconds: 220));
    await expectLater(
      control.readShell(1, id),
      throwsA(isA<SshAuthorizationUnavailable>()),
    );
  });

  for (final stalledClose in [false, true]) {
    test(
      'tunnel copy reset is handled with stalled close=$stalledClose',
      () async {
        final channel = _Channel();
        final sink = StreamController<Uint8List>();
        sink.stream.listen((_) {});
        when(() => channel.stream).thenAnswer(
          (_) =>
              Stream<Uint8List>.error(const SocketException('PRIVATE_RESET')),
        );
        when(() => channel.sink).thenReturn(sink.sink);
        when(() => channel.close()).thenAnswer(
          (_) => stalledClose ? Completer<void>().future : Future<void>.value(),
        );
        when(
          () => client.forwardLocal(
            any(),
            any(),
            localHost: any(named: 'localHost'),
            localPort: any(named: 'localPort'),
          ),
        ).thenAnswer((_) async => channel);
        final forward = await control.startForward(
          conversationId: 1,
          targetId: current.target.id,
          mode: 'local',
          remoteHost: 'localhost',
          remotePort: 9000,
        );
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          forward.port,
        );
        final received = socket.drain<void>();
        await Future<void>.delayed(const Duration(milliseconds: 50));
        socket.destroy();
        await received;
        verify(() => channel.close()).called(1);
        verify(() => channel.destroy()).called(1);
        if (stalledClose) expect(logs.join(), contains('ssh_tunnel_cleanup'));
        expect(logs.join(), contains('ssh_tunnel_bridge'));
        expect(logs.join(), contains('errorCode=ssh_stream_failed'));
        expect(logs.join(), isNot(contains('PRIVATE_RESET')));
        unawaited(sink.close());
      },
    );
  }

  test('only hidden, paused and detached close SSH connections', () {
    const expected = {
      AppLifecycleState.inactive: false,
      AppLifecycleState.resumed: false,
      AppLifecycleState.hidden: true,
      AppLifecycleState.paused: true,
      AppLifecycleState.detached: true,
    };
    expect(expected.keys, containsAll(AppLifecycleState.values));
    for (final MapEntry(key: state, value: closes) in expected.entries) {
      expect(
        sshLifecycleStateClosesConnections(state),
        closes,
        reason: '$state',
      );
    }
  });
}
