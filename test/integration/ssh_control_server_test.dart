// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/features/ssh/data/ssh_control_service.dart';
import 'package:unboundchat/features/ssh/domain/ssh_target_definition.dart';

class _MockAuthority extends Mock implements SshActionAuthority {}

/// Run against an isolated loopback SSH server with password auth for
/// runner/test-secret. Disabled in the standard suite until a test server is
/// explicitly supplied. No production host or credential is used.
void main() {
  final port = int.tryParse(
    Platform.environment['UNBOUND_SSH_TEST_PORT'] ?? '',
  );
  if (port == null) {
    test(
      'isolated SSH server is configured',
      () {},
      skip: 'Set UNBOUND_SSH_TEST_PORT for the isolated SSH integration run.',
    );
    return;
  }

  late _MockAuthority authority;
  late SshControlService control;
  late StreamController<String> revocations;
  late SshTargetDefinition target;
  var password = 'test-secret';

  setUp(() async {
    revocations = StreamController<String>.broadcast();
    authority = _MockAuthority();
    when(() => authority.revokedTargets).thenAnswer((_) => revocations.stream);
    control = SshControlService(authority);
    final pin = await control.probeHostKey('127.0.0.1', port);
    target = SshTargetDefinition(
      id: '6d37744d-f847-49e9-81d6-ed35be93166e',
      label: 'Isolated test server',
      host: '127.0.0.1',
      port: port,
      username: 'runner',
      authentication: 'password',
      hostKeyType: pin.type,
      hostKeyFingerprint: pin.fingerprint,
    );
    password = 'test-secret';
    when(() => authority.authorize(any(), any())).thenAnswer(
      (_) async => SshAuthorizedTarget(
        target,
        jsonEncode({'kind': 'password', 'password': password}),
      ),
    );
  });

  tearDown(() async {
    await control.dispose();
    await revocations.close();
  });

  test('pinned host executes a bounded command', () async {
    final result = await control.execute(
      conversationId: 1,
      targetId: target.id,
      command: 'hello',
    );
    expect(result.stdout, 'ok:hello');
    expect(result.exitCode, 0);
    expect(result.outcomeUnknown, isFalse);
  });

  test('changed host key and wrong password are rejected', () async {
    target = SshTargetDefinition(
      id: target.id,
      label: target.label,
      host: target.host,
      port: target.port,
      username: target.username,
      authentication: target.authentication,
      hostKeyType: target.hostKeyType,
      hostKeyFingerprint: 'SHA256:${'B' * 43}',
    );
    await expectLater(
      control.execute(conversationId: 1, targetId: target.id, command: 'hello'),
      throwsA(anything),
    );
    final pin = await control.probeHostKey('127.0.0.1', port);
    target = SshTargetDefinition(
      id: target.id,
      label: target.label,
      host: target.host,
      port: target.port,
      username: target.username,
      authentication: target.authentication,
      hostKeyType: pin.type,
      hostKeyFingerprint: pin.fingerprint,
    );
    password = 'wrong';
    await expectLater(
      control.execute(conversationId: 1, targetId: target.id, command: 'hello'),
      throwsA(anything),
    );
  });

  test('Stop closes a running command with unknown outcome', () async {
    final stop = Completer<void>();
    final execution = control.execute(
      conversationId: 1,
      targetId: target.id,
      command: 'sleep',
      cancellationSignal: stop.future,
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));
    stop.complete();
    final result = await execution.timeout(const Duration(seconds: 5));
    expect(result.outcomeUnknown, isTrue);
  });

  test('command output is bounded', () async {
    final result = await control.execute(
      conversationId: 1,
      targetId: target.id,
      command: 'large',
    );
    expect(utf8.encode(result.stdout).length, lessThanOrEqualTo(256 * 1024));
    expect(result.truncated, isTrue);
    expect(result.stdout, contains('SSH output truncated'));
  });

  test('exec accepts a shorter timeout for a slow command', () async {
    final watch = Stopwatch()..start();
    final result = await control.execute(
      conversationId: 1,
      targetId: target.id,
      command: 'sleep',
      timeout: const Duration(seconds: 5),
    );
    expect(result.outcomeUnknown, isTrue);
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
  });

  test('shell closes on local revocation', () async {
    final id = await control.openShell(1, target.id);
    await control.writeShell(1, id, 'hello');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    final (output, _) = await control.readShell(1, id);
    expect(output, contains('echo:hello'));
    revocations.add(target.id);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await expectLater(control.readShell(1, id), throwsA(anything));
  });

  test(
    'SFTP list, upload, download, and rename stay on the granted target',
    () async {
      await control.uploadRemote(
        1,
        target.id,
        '/sample.txt',
        utf8.encode('sample'),
      );
      expect(
        await control.listRemote(1, target.id, '/'),
        contains('sample.txt'),
      );
      expect(
        utf8.decode(await control.downloadRemote(1, target.id, '/sample.txt')),
        'sample',
      );
      await control.mutateRemoteFile(
        1,
        target.id,
        operation: 'rename',
        path: '/sample.txt',
        destination: '/renamed.txt',
      );
      expect(
        await control.listRemote(1, target.id, '/'),
        contains('renamed.txt'),
      );
      await control.mutateRemoteFile(
        1,
        target.id,
        operation: 'delete',
        path: '/renamed.txt',
      );
    },
  );

  test('remote text paging and create, append, overwrite modes', () async {
    final path = '/mode-${DateTime.now().microsecondsSinceEpoch}.txt';
    await control.writeRemoteTextFile(
      1,
      target.id,
      path,
      'first',
      mode: 'create',
    );
    await expectLater(
      control.writeRemoteTextFile(1, target.id, path, 'again', mode: 'create'),
      throwsA(anything),
    );
    await control.writeRemoteTextFile(
      1,
      target.id,
      path,
      ' second',
      mode: 'append',
    );
    final page = await control.readRemoteTextFile(
      1,
      target.id,
      path,
      offset: 6,
      limit: 6,
    );
    expect(page.text, 'second');
    expect(page.totalBytes, 12);
    expect(page.nextOffset, 12);
    await control.writeRemoteTextFile(
      1,
      target.id,
      path,
      'new',
      mode: 'overwrite',
    );
    expect((await control.readRemoteTextFile(1, target.id, path)).text, 'new');
    await control.uploadRemote(1, target.id, path, [0, 1, 2, 3]);
    final binary = await control.readRemoteTextFile(1, target.id, path);
    expect(binary.binary, isTrue);
    expect(binary.text, isNull);
    await control.mutateRemoteFile(
      1,
      target.id,
      operation: 'delete',
      path: path,
    );
  });

  test(
    'detached job can start, report output, and stop',
    () async {
      final started = await control.startJob(
        conversationId: 1,
        targetId: target.id,
        command: 'printf ready; sleep 30',
      );
      expect(started.pid, greaterThan(0));
      expect(started.outcomeUnknown, isFalse);
      final status = await control.jobStatus(
        conversationId: 1,
        targetId: target.id,
        jobId: started.jobId,
      );
      expect(status.running, isTrue);
      expect(status.outputTail, contains('ready'));
      await control.stopJob(
        conversationId: 1,
        targetId: target.id,
        jobId: started.jobId,
      );
      final stopped = await control.jobStatus(
        conversationId: 1,
        targetId: target.id,
        jobId: started.jobId,
      );
      expect(stopped.running, isFalse);
    },
    skip: Platform.environment['UNBOUND_SSH_POSIX_TEST'] != '1',
  );

  test('local forward binds loopback and closes on revocation', () async {
    final forward = await control.startForward(
      conversationId: 1,
      targetId: target.id,
      mode: 'local',
      remoteHost: '127.0.0.1',
      remotePort: 9000,
    );
    final socket = await Socket.connect('127.0.0.1', forward.port);
    socket.add(utf8.encode('through-tunnel'));
    final echoed = await socket.first.timeout(const Duration(seconds: 3));
    expect(utf8.decode(echoed), 'through-tunnel');
    socket.destroy();
    revocations.add(target.id);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    await expectLater(
      Socket.connect('127.0.0.1', forward.port),
      throwsA(anything),
    );
  });
}
