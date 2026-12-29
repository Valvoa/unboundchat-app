// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/ssh/data/ssh_authority_service.dart';
import 'package:unboundchat/features/ssh/data/ssh_control_service.dart';
import 'package:unboundchat/features/ssh/domain/ssh_target_definition.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Authority extends Mock implements SshActionAuthority {}

class _Client extends Mock implements SSHClient {}

class _Session extends Mock implements SSHSession {}

void main() {
  late Directory home;
  late SshControlService control;
  late StreamController<String> revocations;
  late List<String> logs;
  late String path;
  var transportFailure = false;
  const targetId = '6d37744d-f847-49e9-81d6-ed35be93166e';

  setUp(() async {
    home = await Directory('.dart_tool').createTemp('ssh-job-test-');
    path = Platform.environment['PATH']!;
    transportFailure = false;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    revocations = StreamController<String>.broadcast();
    final authority = _Authority();
    final client = _Client();
    when(() => authority.revokedTargets).thenAnswer((_) => revocations.stream);
    when(() => authority.authorize(any(), any())).thenAnswer(
      (_) async => const SshAuthorizedTarget(
        SshTargetDefinition(
          id: targetId,
          label: 'Test',
          host: 'localhost',
          port: 22,
          username: 'test',
          authentication: 'password',
          hostKeyType: 'ssh-ed25519',
          hostKeyFingerprint: 'test',
        ),
        'test',
      ),
    );
    when(() => client.close()).thenAnswer((_) async {});
    when(() => client.execute(any())).thenAnswer((call) async {
      if (transportFailure) throw StateError('PRIVATE_TRANSPORT');
      final process = await Process.start(
        '/bin/sh',
        ['-c', call.positionalArguments[0] as String],
        environment: {'HOME': home.absolute.path, 'PATH': path},
      );
      final session = _Session();
      int? code;
      when(
        () => session.stdout,
      ).thenAnswer((_) => process.stdout.map(Uint8List.fromList));
      when(
        () => session.stderr,
      ).thenAnswer((_) => process.stderr.map(Uint8List.fromList));
      when(() => session.done).thenAnswer((_) async {
        code = await process.exitCode;
      });
      when(() => session.exitCode).thenAnswer((_) => code);
      return session;
    });
    control = SshControlService(authority, connect: (_) async => client);
  });

  tearDown(() async {
    await control.dispose();
    await revocations.close();
    AppLogger.instance.clearSessionSink();
    await home.delete(recursive: true);
  });

  Future<SshJobStartOutcome> start(String command) =>
      control.startJob(conversationId: 1, targetId: targetId, command: command);
  Future<SshJobStatusOutcome> status(String id) =>
      control.jobStatus(conversationId: 1, targetId: targetId, jobId: id);
  File artifact(String id, String extension) =>
      File('${home.path}/.unboundchat/jobs/$id.$extension');
  Future<void> finished(String id) async {
    for (var i = 0; i < 100; i++) {
      if (await artifact(id, 'exit').exists()) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    fail('Job did not finish');
  }

  test(
    'transport uncertainty is logged without claiming a remote timeout',
    () async {
      transportFailure = true;
      final result = await start('printf PRIVATE_CONTENT');
      expect(result.outcomeUnknown, isTrue);
      expect(result.pid, isNull);
      expect(logs.join(), contains('event=ui.ssh_stream.degraded'));
      expect(logs.join(), contains('errorCode=agent_ssh_action_failed'));
      expect(
        logs.join(),
        isNot(contains('event=agent.capability_execution.timed_out')),
      );
      expect(logs.join(), isNot(contains('PRIVATE_TRANSPORT')));
      expect(logs.join(), isNot(contains('PRIVATE_CONTENT')));
    },
  );

  test('missing setsid cannot acknowledge a successful launch', () async {
    final bin = await Directory('${home.path}/bin').create();
    for (final name in [
      'mkdir',
      'find',
      'sh',
      'nohup',
      'base64',
      'mkfifo',
      'head',
      'cat',
      'sleep',
      'rm',
    ]) {
      await Link('${bin.path}/$name').create('/usr/bin/$name');
    }
    path = bin.absolute.path;
    final result = await start('printf PRIVATE_CONTENT');
    expect(result.outcomeUnknown, isTrue);
    expect(result.pid, isNull);
    expect(logs.join(), contains('event=agent.capability_execution.failed'));
    expect(logs.join(), isNot(contains('PRIVATE_CONTENT')));
  });

  test('failed setsid startup cannot return the background PID', () async {
    final bin = await Directory('${home.path}/bin').create();
    final fake = File('${bin.path}/setsid');
    await fake.writeAsString('#!/bin/sh\nexit 1\n');
    await Process.run('/bin/chmod', ['+x', fake.path]);
    path = '${bin.absolute.path}:$path';
    final result = await start('printf ready');
    expect(result.outcomeUnknown, isTrue);
    expect(result.pid, isNull);
    expect(logs.join(), contains('event=agent.capability_execution.failed'));
  });

  test('large output is capped without changing command exit status', () async {
    final result = await start('head -c 2097152 /dev/zero; exit 7');
    expect(result.outcomeUnknown, isFalse);
    await finished(result.jobId);
    expect(await artifact(result.jobId, 'log').length(), 1048576);
    expect((await status(result.jobId)).exitCode, 7);
  });

  test(
    'new launch prunes expired completed jobs but preserves active jobs',
    () async {
      final old = await start('printf old');
      await finished(old.jobId);
      await artifact(
        old.jobId,
        'exit',
      ).setLastModified(DateTime.now().subtract(const Duration(days: 9)));
      final active = artifact('active', 'log');
      await active.writeAsString('keep');
      final abandoned = artifact('abandoned', 'pid');
      await abandoned.writeAsString('99999999');
      await artifact('abandoned', 'log').writeAsString('old');
      await abandoned.setLastModified(
        DateTime.now().subtract(const Duration(days: 9)),
      );
      final next = await start('printf next');
      await finished(next.jobId);
      expect(await artifact(old.jobId, 'log').exists(), isFalse);
      expect(await artifact(old.jobId, 'pid').exists(), isFalse);
      expect(await active.readAsString(), 'keep');
      expect(await abandoned.exists(), isFalse);
      expect(await artifact('abandoned', 'log').exists(), isFalse);
    },
  );

  test('Stop confirms a responsive process group has ended', () async {
    final result = await start('sleep 30');
    await control.stopJob(
      conversationId: 1,
      targetId: targetId,
      jobId: result.jobId,
    );
    final stopped = await status(result.jobId);
    expect(stopped.running, isFalse);
    expect(stopped.exitCode, 143);
    expect(logs.join(), contains('event=agent.capability_execution.ok'));
  });

  test(
    'Stop does not publish completion while TERM-resistant child runs',
    () async {
      final result = await start("trap '' TERM; sleep 12; printf survived");
      // Wait until the command installed its handler, independently of launch ack.
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await expectLater(
        control.stopJob(
          conversationId: 1,
          targetId: targetId,
          jobId: result.jobId,
        ),
        throwsStateError,
      );
      expect(await artifact(result.jobId, 'exit').exists(), isFalse);
      expect(
        logs.join(),
        contains('event=agent.capability_execution.timed_out'),
      );
      await Future<void>.delayed(const Duration(seconds: 13));
    },
    timeout: const Timeout(Duration(seconds: 40)),
  );

  test(
    'completed job Stop is idempotent and keeps its actual exit status',
    () async {
      final result = await start('exit 9');
      await finished(result.jobId);
      await control.stopJob(
        conversationId: 1,
        targetId: targetId,
        jobId: result.jobId,
      );
      expect((await status(result.jobId)).exitCode, 9);
    },
  );
}
