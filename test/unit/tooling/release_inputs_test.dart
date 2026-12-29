// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../../../tool/release_inputs.dart';

const _childProcExitTimeout = Duration(seconds: 30);
const _orphanPhaseTimeout = Duration(seconds: 60);
const _consumerLifetime = Duration(seconds: 90);
const _fixtureWaitTimeout = Duration(seconds: 10);

void main() {
  late Directory fixture;
  late _FixturePrepares fixturePrepares;
  setUp(() {
    fixture = Directory.systemTemp.createTempSync('release-inputs-test-');
    fixturePrepares = _FixturePrepares(fixture);
    Directory('${fixture.path}/tool').createSync();
    File('${fixture.path}/.flutter-version').writeAsStringSync('3.44.5\n');
    File('${fixture.path}/tool/release_toolchain_pins.json').writeAsStringSync(
      jsonEncode({'flutter_version': '3.44.5', 'framework_revision': 'a' * 40}),
    );
  });
  tearDown(() async {
    await fixturePrepares.settle();
    fixture.deleteSync(recursive: true);
  });

  Future<ReleaseInputs> prepareUntracked(
    Directory fixture, {
    String? revision,
    String status = '',
    bool warmConfig = false,
    int pubExit = 0,
    String pubOutput = '',
    Directory? selectedStage,
    ReleaseInputFiles? files,
  }) => prepareReleaseInputs(
    projectRoot: fixture.path,
    files:
        files ??
        _ProcFiles(
          (Directory('${fixture.path}/empty-proc')..createSync()).path,
        ),
    sdk: '${fixture.path}/sdk',
    stage: selectedStage ?? Directory('${fixture.path}/build/release-inputs'),
    processRunner:
        (
          command,
          args, {
          required workingDirectory,
          required environment,
        }) async {
          if (command == 'git') {
            expect(args, contains('--no-optional-locks'));
            if (args.contains('HEAD')) {
              expect(args.sublist(args.length - 2), ['rev-parse', 'HEAD']);
            } else {
              expect(args.sublist(args.length - 3), [
                'status',
                '--porcelain',
                '--untracked-files=all',
              ]);
            }
            return ProcessResult(
              0,
              0,
              args.contains('HEAD') ? revision ?? 'a' * 40 : status,
              '',
            );
          }
          expect(
            command,
            p.join(
              fixture.path,
              'sdk',
              'bin',
              Platform.isWindows ? 'flutter.bat' : 'flutter',
            ),
          );
          expect(args, ['pub', 'get', '--enforce-lockfile']);
          final cache = Directory(environment['PUB_CACHE']!);
          expect(cache.listSync(), isEmpty);
          final warm = Directory(
            '${fixture.path}/shared/hosted/pub.dev/pkg-1.0',
          )..createSync(recursive: true);
          File(
            '${warm.path}/file.dart',
          ).writeAsStringSync('changed cached package');
          final package =
              warmConfig
                    ? warm
                    : Directory('${cache.path}/hosted/pub.dev/pkg-1.0')
                ..createSync(recursive: true);
          final engine = Directory(
            '${fixture.path}/sdk/bin/cache/pkg/sky_engine',
          )..createSync(recursive: true);
          final config = File('${fixture.path}/.dart_tool/package_config.json');
          config.parent.createSync(recursive: true);
          config.writeAsStringSync(
            jsonEncode({
              'packages': [
                {'name': 'pkg', 'rootUri': package.uri.toString()},
                {'name': 'sky_engine', 'rootUri': engine.uri.toString()},
                {'name': 'unboundchat', 'rootUri': fixture.uri.toString()},
              ],
            }),
          );
          File(
            '${fixture.path}/.dart_tool/package_graph.json',
          ).writeAsStringSync('new graph');
          File(
            '${fixture.path}/.flutter-plugins-dependencies',
          ).writeAsStringSync('new plugins');
          return ProcessResult(0, pubExit, pubOutput, pubOutput);
        },
  );

  Future<ReleaseInputs> prepare({
    String? revision,
    String status = '',
    bool warmConfig = false,
    int pubExit = 0,
    String pubOutput = '',
    Directory? selectedStage,
    ReleaseInputFiles? files,
    String? phase,
  }) => fixturePrepares.track(
    prepareUntracked(
      fixture,
      revision: revision,
      status: status,
      warmConfig: warmConfig,
      pubExit: pubExit,
      pubOutput: pubOutput,
      selectedStage: selectedStage,
      files: files,
    ),
    phase,
  );

  test('pub refusal redacts credentials in both output streams', () async {
    await expectLater(
      prepare(
        pubExit: 65,
        pubOutput:
            'Authorization: Bearer abc.def.ghi\nhttps://example.test/?token=secret-query',
      ),
      throwsA(
        isA<ReleaseInputFailure>().having(
          (e) => e.message,
          'safe diagnostic',
          allOf(
            contains('exit 65'),
            isNot(contains('abc.def.ghi')),
            isNot(contains('secret-query')),
          ),
        ),
      ),
    );
  });

  test('parent GIT_DIR cannot redirect the real SDK check', () async {
    Future<String> git(String root, List<String> args) async {
      final result = await Process.run(
        'git',
        ['-C', root, ...args],
        environment: {'GIT_CONFIG_NOSYSTEM': '1'},
        includeParentEnvironment: true,
      );
      expect(result.exitCode, 0, reason: result.stderr.toString());
      return result.stdout.toString().trim();
    }

    final sdk = Directory('${fixture.path}/sdk')..createSync();
    final other = Directory('${fixture.path}/other')..createSync();
    for (final repo in [sdk, other]) {
      await git(repo.path, ['init']);
      await git(repo.path, [
        '-c',
        'user.name=Test',
        '-c',
        'user.email=test@example.test',
        'commit',
        '--allow-empty',
        '-m',
        repo.path,
      ]);
    }
    final revision = await git(sdk.path, ['rev-parse', 'HEAD']);
    File('${fixture.path}/tool/release_toolchain_pins.json').writeAsStringSync(
      jsonEncode({'flutter_version': '3.44.5', 'framework_revision': revision}),
    );
    final launcher = File('${sdk.path}/bin/flutter');
    launcher.parent.createSync();
    launcher.writeAsStringSync('''#!/usr/bin/env python3
import os,json,pathlib
cache=pathlib.Path(os.environ['PUB_CACHE'])/'pkg'
cache.mkdir()
config=pathlib.Path('.dart_tool/package_config.json')
config.parent.mkdir(exist_ok=True)
config.write_text(json.dumps({'packages':[{'name':'pkg','rootUri':cache.as_uri()}]}))
''');
    await Process.run('chmod', ['+x', launcher.path]);
    final script = File('${fixture.path}/verify.dart')
      ..writeAsStringSync('''
import 'dart:io';
import '${File('tool/release_inputs.dart').absolute.uri}';
Future<void> main(List<String> args) async {
  final inputs = await prepareReleaseInputs(projectRoot: args[0],
    sdk: '\${args[0]}/sdk', stage: Directory('\${args[0]}/build/release-inputs'));
  await inputs.dispose();
}
''');
    // These ignored fake tools are not part of the SDK's tracked tree.
    File('${sdk.path}/.git/info/exclude').writeAsStringSync('bin/\n');
    // Not the `dart` wrapper on PATH: with this GIT_DIR it reads a foreign HEAD,
    // takes the shared SDK for outdated and deletes its flutter.version.json,
    // which fails a `flutter pub get` running beside it on the same machine.
    final result = await Process.run(
      p.join(runningFlutterSdk(), 'bin', 'cache', 'dart-sdk', 'bin', 'dart'),
      [
        '--packages=${File('.dart_tool/package_config.json').absolute.path}',
        script.path,
        fixture.path,
      ],
      environment: {
        'GIT_DIR': '${other.path}/.git',
        'GIT_CONFIG_COUNT': '1',
        'GIT_CONFIG_KEY_0': 'alias.status',
        'GIT_CONFIG_VALUE_0': '!false',
        'GIT_FUTURE_REDIRECTION': 'sentinel',
      },
    );
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }, skip: !Platform.isLinux);

  test('repository Flutter version has one source', () {
    final pins =
        jsonDecode(File('tool/release_toolchain_pins.json').readAsStringSync())
            as Map;
    expect(
      pins['flutter_version'],
      File('.flutter-version').readAsStringSync().trim(),
    );
  });
  test('version drift refuses with corrective action', () async {
    File('${fixture.path}/.flutter-version').writeAsStringSync('0.0.0');
    await expectLater(
      prepare(),
      throwsA(
        isA<ReleaseInputFailure>().having(
          (error) => error.message,
          'remedy',
          contains('Restore .flutter-version'),
        ),
      ),
    );
  });
  test('wrong SDK revision refuses before pub', () async {
    await expectLater(
      prepare(revision: 'b' * 40),
      throwsA(
        isA<ReleaseInputFailure>().having(
          (e) => e.message,
          'cause and fix',
          allOf(contains('revision mismatch'), contains('git clone --branch')),
        ),
      ),
    );
  });
  test('dirty SDK refuses before pub', () async {
    await expectLater(
      prepare(status: ' M bin/internal/engine.version\n'),
      throwsA(
        isA<ReleaseInputFailure>().having(
          (e) => e.message,
          'cause and fix',
          allOf(contains('engine.version'), contains('restore --source=')),
        ),
      ),
    );
  });
  test('untracked SDK files refuse before pub', () async {
    await expectLater(
      prepare(status: '?? unexpected-sdk-file\n'),
      throwsA(
        isA<ReleaseInputFailure>().having(
          (e) => e.message,
          'cause',
          contains('unexpected-sdk-file'),
        ),
      ),
    );
  });
  test(
    'changed shared cached package cannot enter release configuration',
    () async {
      await expectLater(
        prepare(warmConfig: true),
        throwsA(
          isA<ReleaseInputFailure>().having(
            (e) => e.message,
            'cause and fix',
            allOf(
              contains('outside the private PUB_CACHE'),
              contains('Remove .dart_tool/package_config.json'),
            ),
          ),
        ),
      );
    },
  );
  test('fresh pub is enforced and private cache is cleaned', () async {
    final inputs = await prepare();
    expect(
      p.isWithin(
        p.join(fixture.path, 'build/release-inputs'),
        inputs.environment['PUB_CACHE']!,
      ),
      isTrue,
    );
    expect(Directory(inputs.pubCache).existsSync(), isTrue);
    await inputs.dispose();
    expect(Directory(inputs.pubCache).existsSync(), isFalse);
  });
  test('pub failure refuses and removes its cache', () async {
    final original = File('${fixture.path}/.dart_tool/package_config.json');
    original.parent.createSync();
    original.writeAsStringSync('original config');
    await expectLater(
      prepare(pubExit: 65),
      throwsA(isA<ReleaseInputFailure>()),
    );
    expect(
      Directory(
        '${fixture.path}/build/release-inputs',
      ).listSync().where((e) => p.basename(e.path) != '.release.lock'),
      isEmpty,
    );
    expect(original.readAsStringSync(), 'original config');
    expect(
      File('${fixture.path}/.dart_tool/package_graph.json').existsSync(),
      isFalse,
    );
    expect(
      File('${fixture.path}/.flutter-plugins-dependencies').existsSync(),
      isFalse,
    );
  });
  test('checkout overlap refuses before pub with named lock path', () async {
    final first = await prepare();
    addTearDown(first.dispose);
    await expectLater(
      prepare(),
      throwsA(
        isA<ReleaseInputFailure>().having(
          (e) => e.message,
          'lock refusal',
          allOf(
            contains('release_checkout_busy'),
            contains('${fixture.path}/build/release-inputs/.release.lock'),
          ),
        ),
      ),
    );
    expect(first.cache.existsSync(), isTrue);
  });

  test(
    'selected cache survives and every older direct cache is pruned',
    () async {
      final stage = Directory('${fixture.path}/build/release-inputs')
        ..createSync(recursive: true);
      final old = Directory('${stage.path}/release-pub-cache-old')
        ..createSync();
      final unrelated = Directory('${stage.path}/other')..createSync();
      final inputs = await prepare();
      addTearDown(inputs.dispose);
      expect(inputs.cache.existsSync(), isTrue);
      expect(old.existsSync(), isFalse);
      expect(unrelated.existsSync(), isTrue);
    },
  );

  test('leftover lock file never blocks or changes inode contents', () async {
    final lock = File('${fixture.path}/build/release-inputs/.release.lock');
    lock.parent.createSync(recursive: true);
    lock.writeAsStringSync('leftover');
    final old = Directory('${lock.parent.path}/release-pub-cache-old')
      ..createSync();
    final inputs = await prepare();
    addTearDown(inputs.dispose);
    expect(old.existsSync(), isFalse);
    await inputs.releaseCheckoutForTesting();
    expect(lock.readAsStringSync(), 'leftover');
  });

  test('cache symlink is never followed and its target survives', () async {
    final stage = Directory('${fixture.path}/build/release-inputs')
      ..createSync(recursive: true);
    final target = Directory('${fixture.path}/outside')..createSync();
    final sentinel = File('${target.path}/sentinel')
      ..writeAsStringSync('whole');
    Link('${stage.path}/release-pub-cache-link').createSync(target.path);
    final inputs = await prepare();
    addTearDown(inputs.dispose);
    expect(sentinel.readAsStringSync(), 'whole');
    expect(
      FileSystemEntity.typeSync(
        '${stage.path}/release-pub-cache-link',
        followLinks: false,
      ),
      FileSystemEntityType.notFound,
    );
  });

  test(
    'stage resolving outside checkout is refused before any write',
    () async {
      final outside = Directory.systemTemp.createTempSync('release-outside-');
      addTearDown(() => outside.deleteSync(recursive: true));
      Directory('${fixture.path}/build').createSync();
      Link('${fixture.path}/build/release-inputs').createSync(outside.path);
      await expectLater(
        prepare(),
        throwsA(
          isA<ReleaseInputFailure>().having(
            (e) => e.message,
            'stage refusal',
            contains('release_stage_outside_project'),
          ),
        ),
      );
      expect(outside.listSync(), isEmpty);
      Link('${fixture.path}/build/release-inputs').deleteSync();
      final canonical = await prepare(
        selectedStage: Directory(
          '${fixture.path}/transient-parent/../build/release-inputs',
        ),
      );
      addTearDown(canonical.dispose);
      expect(
        Directory('${fixture.path}/transient-parent').existsSync(),
        isFalse,
      );
      expect(canonical.cache.existsSync(), isTrue);
    },
  );

  Future<void> orphanConsumerTest() async {
    const listenerTimeout = Duration(seconds: 5);
    final prepares = fixturePrepares;
    final acceptedSockets = <Socket>[];
    final firstSocket = Completer<Socket>();
    var closing = false;
    Future<ServerSocket>? binding;
    Future<Process>? startingHolder;
    Future<String>? holderErrors;
    int? phaseMicros;
    int? exitMicros;
    addTearDown(() async {
      final clock = Stopwatch()..start();
      closing = true;
      for (final socket in acceptedSockets) {
        socket.destroy();
      }
      try {
        final start = startingHolder;
        if (start != null) {
          // Keep cleanup attached even if the startup deadline expires.
          final stopped = start.then<void>((child) async {
            child.kill(ProcessSignal.sigkill);
            try {
              await _waitForHolderExit(child);
            } finally {
              await _fixtureWait(holderErrors!, 'holder stderr EOF');
            }
          }, onError: (Object _) {});
          await _fixtureWait(
            stopped,
            'holder startup and cleanup',
            _fixtureWaitTimeout * 3,
          );
        }
      } finally {
        final bind = binding;
        if (bind != null) {
          final closed = bind.then<void>((listener) async {
            await _fixtureWait(
              listener.close(),
              'listener close',
              listenerTimeout,
            );
          }, onError: (Object _) {});
          await _fixtureWait(
            closed,
            'listener bind and close',
            listenerTimeout * 2,
          );
        }
      }
      if (phaseMicros != null && exitMicros != null) {
        stderr.writeln(
          'Orphan fixture timings (µs): phase=$phaseMicros '
          'consumer exit=$exitMicros teardown=${clock.elapsedMicroseconds}',
        );
      }
    });
    final bind = binding = ServerSocket.bind(InternetAddress.loopbackIPv4, 0)
        .then((listener) {
          listener.listen((socket) {
            if (closing) {
              socket.destroy();
              return;
            }
            acceptedSockets.add(socket);
            if (!firstSocket.isCompleted) firstSocket.complete(socket);
          });
          return listener;
        });
    final listener = await _fixtureWait(bind, 'listener bind', listenerTimeout);
    final script = File('${fixture.path}/holder.dart');
    script.writeAsStringSync('''import 'dart:convert';
import 'dart:io';
import '${File('tool/release_inputs.dart').absolute.uri}';
Future<void> main(List<String> args) async {
  final clock = Stopwatch()..start();
  if (args[0] == '--consumer') {
    final channel = await Socket.connect(InternetAddress.loopbackIPv4,
      int.parse(args[1]), timeout: const Duration(seconds: 10));
    try {
      final remaining = const Duration(seconds: ${_consumerLifetime.inSeconds}) -
          clock.elapsed;
      if (remaining > Duration.zero) {
        await channel.drain<void>().timeout(remaining, onTimeout: () {});
      }
    } finally {
      channel.destroy();
    }
    return;
  }
  final inputs = await prepareReleaseInputs(projectRoot: args[0],
    sdk: '\${args[0]}/sdk', stage: Directory('\${args[0]}/build/release-inputs'),
    processRunner: (command, arguments, {required workingDirectory, required environment}) async {
      if (command == 'git') return ProcessResult(0, 0, arguments.contains('HEAD') ? 'a' * 40 : '', '');
      final pkg = Directory('\${environment['PUB_CACHE']}/pkg')..createSync();
      final config = File('\${args[0]}/.dart_tool/package_config.json');
      config.parent.createSync(recursive: true);
      config.writeAsStringSync(jsonEncode({'packages':[{'name':'pkg','rootUri':pkg.uri.toString()}]}));
      return ProcessResult(0,0,'','');
    });
  final consumer = await Process.start(Platform.resolvedExecutable,
    ['--packages=\${args[2]}', Platform.script.toFilePath(), '--consumer', args[1]],
    workingDirectory: inputs.pubCache,
    mode: ProcessStartMode.detached);
  stdout.writeln('\${inputs.pubCache}|\${consumer.pid}');
  await stdin.first;
}
''');
    final packages = File('.dart_tool/package_config.json').absolute.path;
    final phaseClock = Stopwatch()..start();
    prepares.holderMayWrite = true;
    final start = startingHolder =
        Process.start('dart', [
          '--packages=$packages',
          script.path,
          fixture.path,
          '${listener.port}',
          packages,
        ]).then(
          (child) {
            holderErrors = child.stderr.transform(utf8.decoder).join();
            unawaited(
              child.exitCode.then((_) => prepares.holderMayWrite = false),
            );
            return child;
          },
          onError: (Object error, StackTrace stack) {
            prepares.holderMayWrite = false;
            Error.throwWithStackTrace(error, stack);
          },
        );
    final child = await _fixtureWait(start, 'holder start');
    final errors = holderErrors!;
    const phaseDescription = 'orphan phase through socket destruction';

    Duration phaseRemaining() {
      final remaining = _orphanPhaseTimeout - phaseClock.elapsed;
      if (remaining <= Duration.zero) {
        throw TimeoutException(phaseDescription, _orphanPhaseTimeout);
      }
      return remaining;
    }

    Future<ReleaseInputs> prepareWithin(
      String phase, {
      ReleaseInputFiles? files,
    }) {
      return _fixtureWait(prepare(files: files, phase: phase), phase);
    }

    late String oldPath;
    late int consumerPid;
    late Directory proc;
    late _ProcFiles files;
    Future<void> runPhase() async {
      final line = await _fixtureWait(
        child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first,
        'holder stdout cache and PID line',
        const Duration(seconds: 30),
      );
      phaseRemaining();
      final parts = line.split('|');
      oldPath = parts[0];
      consumerPid = int.parse(parts[1]);
      final channel = await _fixtureWait(firstSocket.future, 'consumer accept');
      phaseRemaining();
      expect(Directory(oldPath).existsSync(), isTrue);
      phaseRemaining();
      await expectLater(
        prepareWithin('contention prepare'),
        throwsA(
          isA<ReleaseInputFailure>().having(
            (e) => e.message,
            'contention',
            allOf(contains('release_checkout_busy'), contains('.release.lock')),
          ),
        ),
      );
      phaseRemaining();
      expect(Directory(oldPath).existsSync(), isTrue);
      phaseRemaining();
      expect(child.kill(ProcessSignal.sigkill), isTrue);
      await _waitForHolderExit(child);
      phaseRemaining();
      expect(await child.exitCode, isNot(0));
      await _fixtureWait(errors, 'holder stderr EOF');
      phaseRemaining();
      expect(await errors, isEmpty);
      proc = Directory('${fixture.path}/proc')..createSync();
      Link('${proc.path}/$consumerPid').createSync('/proc/$consumerPid');
      files = _ProcFiles(proc.path);
      phaseRemaining();
      final next = await prepareWithin('orphan cache prepare', files: files);
      phaseRemaining();
      expect(next.cache.existsSync(), isTrue);
      expect(Directory(oldPath).existsSync(), isTrue);
      expect(
        files.messages,
        contains(
          allOf(contains(oldPath), contains('in use by pid $consumerPid')),
        ),
      );
      phaseRemaining();
      await _fixtureWait(
        next.releaseCheckoutForTesting(),
        'orphan checkout release',
      );
      phaseRemaining();
      channel.destroy();
      phaseRemaining();
      phaseMicros = phaseClock.elapsedMicroseconds;
    }

    final remaining = phaseRemaining();
    await _fixtureWait(runPhase(), phaseDescription, remaining);

    Future<void> verifyPrune() async {
      final exitClock = Stopwatch()..start();
      // Remove the proc-view entry only once the kernel reports exit/zombie.
      final consumerExited = await _waitForConsumerExit(consumerPid);
      exitMicros = exitClock.elapsedMicroseconds;
      expect(
        consumerExited,
        isTrue,
        reason: 'consumer must exit before retrying prune',
      );
      Link('${proc.path}/$consumerPid').deleteSync();
      await prepareWithin('post-exit prepare', files: files);
      expect(Directory(oldPath).existsSync(), isFalse);
    }

    await verifyPrune();
  }

  test(
    'orphan consumer keeps cache after driver death until consumer exits',
    orphanConsumerTest,
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test(
    'failed replacement restores all saved files and keeps previous cache whole',
    () async {
      final previous = await prepare();
      final config = File('${fixture.path}/.dart_tool/package_config.json');
      final graph = File('${fixture.path}/.dart_tool/package_graph.json');
      final plugins = File('${fixture.path}/.flutter-plugins-dependencies');
      final before = [
        config.readAsBytesSync(),
        graph.readAsBytesSync(),
        plugins.readAsBytesSync(),
      ];
      final sentinel = File('${previous.pubCache}/pkg-sentinel')
        ..writeAsStringSync('whole');
      await previous.releaseCheckoutForTesting();
      await expectLater(
        prepare(pubExit: 65),
        throwsA(isA<ReleaseInputFailure>()),
      );
      expect([
        config.readAsBytesSync(),
        graph.readAsBytesSync(),
        plugins.readAsBytesSync(),
      ], before);
      expect(sentinel.readAsStringSync(), 'whole');
      final entries = Directory(
        '${fixture.path}/build/release-inputs',
      ).listSync().whereType<Directory>();
      expect(entries.map((e) => e.path), [previous.pubCache]);
      final selectedUri =
          (jsonDecode(config.readAsStringSync())
                  as Map)['packages'][0]['rootUri']
              as String;
      expect(Directory.fromUri(Uri.parse(selectedUri)).existsSync(), isTrue);
      final next = await prepare();
      addTearDown(next.dispose);
      expect(previous.cache.existsSync(), isFalse);
      expect(next.cache.existsSync(), isTrue);
    },
  );

  test(
    'snapshot read failure disposes its new cache without pruning',
    () async {
      final stage = Directory('${fixture.path}/build/release-inputs')
        ..createSync(recursive: true);
      final old = Directory('${stage.path}/release-pub-cache-old')
        ..createSync();
      final files = _FaultFiles(
        procRoot: (Directory('${fixture.path}/empty-proc')..createSync()).path,
        snapshotFailure: true,
      );
      await expectLater(
        prepare(files: files),
        throwsA(
          isA<ReleaseInputFailure>().having(
            (e) => e.message,
            'original',
            contains('snapshot sentinel'),
          ),
        ),
      );
      expect(stage.listSync().whereType<Directory>().map((e) => e.path), [
        old.path,
      ]);
      final next = await prepare();
      addTearDown(next.dispose);
      expect(old.existsSync(), isFalse);
    },
  );

  test(
    'restore failure preserves original error and still disposes new cache',
    () async {
      final stage = Directory('${fixture.path}/build/release-inputs')
        ..createSync(recursive: true);
      final old = Directory('${stage.path}/release-pub-cache-old')
        ..createSync();
      final sentinel = File('${old.path}/sentinel')..writeAsStringSync('whole');
      final config = File('${fixture.path}/.dart_tool/package_config.json');
      config.parent.createSync();
      config.writeAsStringSync('previous config');
      for (final name in [
        'package_graph.json',
        '../.flutter-plugins-dependencies',
      ]) {
        File('${config.parent.path}/$name').writeAsStringSync(name);
      }
      final files = _FaultFiles(
        procRoot: (Directory('${fixture.path}/empty-proc')..createSync()).path,
        restoreFailure: true,
      );
      await expectLater(
        prepare(pubExit: 65, files: files),
        throwsA(
          isA<ReleaseInputFailure>().having(
            (e) => e.message,
            'original',
            contains('exit 65'),
          ),
        ),
      );
      expect(config.readAsStringSync(), 'previous config');
      expect(sentinel.readAsStringSync(), 'whole');
      expect(stage.listSync().whereType<Directory>().map((e) => e.path), [
        old.path,
      ]);
      expect(
        files.messages.single,
        allOf(contains('release_restore_failed'), contains('restore sentinel')),
      );
      expect(
        File(
          '${fixture.path}/.flutter-plugins-dependencies',
        ).readAsStringSync(),
        '../.flutter-plugins-dependencies',
      );
    },
  );

  for (final source in ['fd', 'maps']) {
    test(
      'process $source reference retains cache with pid diagnostic',
      () async {
        final stage = Directory('${fixture.path}/build/release-inputs')
          ..createSync(recursive: true);
        final old = Directory('${stage.path}/release-pub-cache-old')
          ..createSync();
        final process = Directory('${fixture.path}/proc/456')
          ..createSync(recursive: true);
        Link('${process.path}/cwd').createSync(fixture.path);
        Directory('${process.path}/fd').createSync();
        if (source == 'fd') {
          Link(
            '${process.path}/fd/3',
          ).createSync('${old.path}/open file (deleted)');
        }
        File('${process.path}/maps').writeAsStringSync(
          source == 'maps'
              ? '1000-2000 r--p 00000000 00:00 123 ${old.path}/mapped file\n'
              : '',
        );
        final files = _ProcFiles(process.parent.path);
        final inputs = await prepare(files: files);
        addTearDown(inputs.dispose);
        expect(old.existsSync(), isTrue);
        expect(
          files.messages.single,
          allOf(contains(old.path), contains('in use by pid 456')),
        );
      },
      skip: !Platform.isLinux,
    );
  }
  for (final missing in [
    'fd',
    'fd target',
    'maps',
    'maps format',
    'maps encoding',
  ]) {
    test('partial $missing inspection retains cache', () async {
      final stage = Directory('${fixture.path}/build/release-inputs')
        ..createSync(recursive: true);
      final old = Directory('${stage.path}/release-pub-cache-old')
        ..createSync();
      final process = Directory('${fixture.path}/proc/456')
        ..createSync(recursive: true);
      Link('${process.path}/cwd').createSync(fixture.path);
      if (missing != 'fd') Directory('${process.path}/fd').createSync();
      if (missing == 'fd target') {
        File('${process.path}/fd/3').writeAsStringSync('not a link');
      }
      if (missing != 'maps') {
        File('${process.path}/maps').writeAsStringSync(
          missing == 'maps format' ? 'partial maps record' : '',
        );
      }
      if (missing == 'maps encoding') {
        File('${process.path}/maps').writeAsBytesSync([0xff]);
      }
      final files = _ProcFiles(process.parent.path);
      final inputs = await prepare(files: files);
      addTearDown(inputs.dispose);
      expect(old.existsSync(), isTrue);
      expect(
        files.messages.single,
        allOf(contains(old.path), contains('in-use check failed')),
      );
    }, skip: !Platform.isLinux);
  }

  test(
    'partial process inspection keeps cache with a reported reason',
    () async {
      final stage = Directory('${fixture.path}/build/release-inputs')
        ..createSync(recursive: true);
      final old = Directory('${stage.path}/release-pub-cache-old')
        ..createSync();
      final proc = Directory('${fixture.path}/proc')..createSync();
      Directory('${proc.path}/123').createSync();
      final files = _ProcFiles(proc.path);
      final inputs = await prepare(files: files);
      addTearDown(inputs.dispose);
      expect(old.existsSync(), isTrue);
      expect(
        files.messages.single,
        allOf(contains(old.path), contains('in-use check failed')),
      );
    },
    skip: !Platform.isLinux,
  );

  test(
    'real proc prunes unused cache despite unreadable foreign processes',
    () async {
      final root = _privateProcView(fixture);
      final files = _ProcFiles(root.path);
      int? unreadableForeignStart(String path) {
        try {
          if (files.processOwnerUid(path) == files.currentUserId) {
            return null;
          }
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode == 2) return null;
          rethrow;
        }
        try {
          files.processLinkTarget('$path/cwd');
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode == 13) {
            try {
              return _procStartTicks(path);
            } on FileSystemException catch (error) {
              if (error.osError?.errorCode == 2 ||
                  error.osError?.errorCode == 3) {
                return null;
              }
              rethrow;
            }
          }
        }
        return null;
      }

      final foreignStarts = <String, int>{};
      for (final entry in root.listSync(followLinks: false)) {
        if (!RegExp(r'^[0-9]+$').hasMatch(p.basename(entry.path))) continue;
        final start = unreadableForeignStart(entry.path);
        if (start != null) foreignStarts[entry.path] = start;
      }
      final unreadableForeign = foreignStarts.length;
      expect(
        unreadableForeign,
        greaterThan(0),
        reason: 'real host regression requires unreadable foreign processes',
      );
      final old = Directory(
        '${fixture.path}/build/release-inputs/release-pub-cache-old',
      )..createSync(recursive: true);
      final inputs = await prepare(files: files);
      addTearDown(inputs.dispose);
      expect(
        foreignStarts.entries.any(
          (entry) => unreadableForeignStart(entry.key) == entry.value,
        ),
        isTrue,
        reason:
            'real host regression requires unreadable foreign processes '
            'to survive the scan',
      );
      expect(old.existsSync(), isFalse, reason: files.messages.join('\n'));
      expect(files.messages, isEmpty);
    },
    skip: !Platform.isLinux,
  );

  for (final reference in ['cwd', 'fd']) {
    test(
      'real proc $reference consumer keeps cache until child exits',
      () async {
        final old = Directory(
          '${fixture.path}/build/release-inputs/release-pub-cache-old',
        )..createSync(recursive: true);
        final sentinel = File('${old.path}/open-file')
          ..writeAsStringSync('fixture');
        // Only a temporary cache and a shell child; no app or real home data.
        final child = await Process.start('/bin/sh', [
          '-c',
          reference == 'fd'
              ? 'exec 3<"\$1"; echo ready; read answer'
              : 'echo ready; read answer',
          'cache-holder',
          sentinel.path,
        ], workingDirectory: reference == 'cwd' ? old.path : fixture.path);
        final errors = child.stderr.transform(utf8.decoder).join();
        addTearDown(() async {
          child.kill(ProcessSignal.sigkill);
          await child.exitCode;
        });
        expect(
          await child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 10)),
          'ready',
        );
        final files = _ProcFiles(
          _privateProcView(fixture, childPid: child.pid).path,
        );
        final inputs = await prepare(files: files);
        addTearDown(inputs.dispose);
        expect(old.existsSync(), isTrue);
        expect(
          files.messages,
          contains(
            allOf(contains(old.path), contains('in use by pid ${child.pid}')),
          ),
        );
        await inputs.releaseCheckoutForTesting();
        child.stdin.writeln('exit');
        await child.stdin.close();
        expect(await child.exitCode.timeout(const Duration(seconds: 10)), 0);
        expect(await errors, isEmpty);
        await _waitForChildProcExit(child.pid);
        files.messages.clear();
        final next = await prepare(files: files);
        addTearDown(next.dispose);
        expect(old.existsSync(), isFalse, reason: files.messages.join('\n'));
        final pruneOutcome = files.messages
            .where((message) => message.contains(': ${inputs.cache.path}: '))
            .join('\n');
        expect(
          inputs.cache.existsSync(),
          isFalse,
          reason:
              'First prepare cache ${inputs.cache.path}: '
              '${pruneOutcome.isEmpty ? 'no prune diagnostic recorded' : pruneOutcome}',
        );
        expect(files.messages, isEmpty);
      },
      skip: !Platform.isLinux,
      timeout: const Timeout.factor(2),
    );
  }

  Future<void> expectCacheKept(Directory old, _ProcFiles files) async {
    final inputs = await prepare(files: files);
    try {
      expect(old.existsSync(), isTrue);
      expect(
        files.messages.single,
        allOf(contains(old.path), contains('in-use check failed')),
      );
    } finally {
      await inputs.dispose();
    }
  }

  Future<void> expectPrivateViewPrunes(Directory old, int noisePid) async {
    final view = _privateProcView(fixture);
    expect(Link('${view.path}/$noisePid').existsSync(), isFalse);
    final files = _ProcFiles(view.path);
    final inputs = await prepare(files: files);
    addTearDown(inputs.dispose);
    expect(old.existsSync(), isFalse, reason: files.messages.join('\n'));
    expect(files.messages, isEmpty);
  }

  test(
    'private proc view excludes a foreign process with readable cwd',
    () async {
      final old = Directory(
        '${fixture.path}/build/release-inputs/release-pub-cache-old',
      )..createSync(recursive: true);
      final foreignPid = pid + 1;
      final process = Directory('${fixture.path}/proc/$foreignPid')
        ..createSync(recursive: true);
      Link('${process.path}/cwd').createSync(fixture.path);
      // Omit fd so directory listing fails even under a privileged test user.
      final source = _OwnershipFiles(process.parent.path, 'foreign');

      final view = _privateProcView(fixture, source: source);
      final files = _OwnershipFiles(view.path, 'foreign');
      final inputs = await prepare(files: files);
      addTearDown(inputs.dispose);
      expect(
        Link('${view.path}/$foreignPid').existsSync(),
        isFalse,
        reason: files.messages.join('\n'),
      );
      expect(old.existsSync(), isFalse);
      expect(files.messages, isEmpty);
    },
    skip: !Platform.isLinux,
  );

  test('private proc view excludes an own-user file churner', () async {
    final target = File('${fixture.path}/churn-target')..createSync();
    final cue = File('${fixture.path}/churn-stdin')..createSync();
    final churnerPid = await _startProcNoise(
      'sup1-7-proc-churner',
      '''
import os, sys, time

path = sys.argv[2]
with open(path, 'rb') as source:
    os.dup2(source.fileno(), 8)
print(os.getpid(), flush=True)
while not os.read(0, 1):
    time.sleep(0.001)
os.close(8)
while True:
    with open(path, 'rb'):
        pass
''',
      arguments: [target.path],
      stdinFile: cue,
    );
    if (churnerPid == null) return;

    final old = Directory(
      '${fixture.path}/build/release-inputs/release-pub-cache-old',
    )..createSync(recursive: true);
    final view = _noiseProcView(fixture, churnerPid);
    final isolated = _ChurningProcFiles(
      view.path,
      churnerPid,
      cue,
      cachePath: old.path,
    );
    expect(
      isolated.processOwnerUid('${view.path}/$churnerPid'),
      isolated.currentUserId,
    );
    await expectCacheKept(old, isolated);
    expect(isolated.missingReads, 2);

    await expectPrivateViewPrunes(old, churnerPid);
  }, skip: !Platform.isLinux);

  test(
    'private proc view excludes an unreadable own-user sleeper',
    () async {
      final old = Directory(
        '${fixture.path}/build/release-inputs/release-pub-cache-old',
      )..createSync(recursive: true);
      final sleeper = await _startProcNoise('sup1-7-proc-sleeper', '''
import ctypes, os, time

# PR_SET_DUMPABLE = 4
prctl = getattr(ctypes.CDLL(None, use_errno=True), 'prctl', None)
if prctl is None:
    print(f'{os.getpid()} PR_SET_DUMPABLE unavailable (no prctl)', flush=True)
elif prctl(4, 0, 0, 0, 0) != 0:
    print(f'{os.getpid()} PR_SET_DUMPABLE failed with errno {ctypes.get_errno()}', flush=True)
else:
    print(os.getpid(), flush=True)
    time.sleep(119)
''');
      if (sleeper == null) return;
      final view = _noiseProcView(fixture, sleeper);
      final files = _ProcFiles(view.path);
      final process = '${view.path}/$sleeper';
      if (files.processOwnerUid(process) != files.currentUserId) {
        markTestSkipped(
          'Non-dumpable process has a foreign proc directory UID',
        );
        return;
      }
      try {
        files.processLinkTarget('$process/cwd');
        markTestSkipped('Non-dumpable same-user process cwd is readable');
        return;
      } on FileSystemException catch (error) {
        expect(error.osError?.errorCode, 13);
      }
      await expectCacheKept(old, files);
      await expectPrivateViewPrunes(old, sleeper);
    },
    skip: !Platform.isLinux,
  );

  for (final owner in ['foreign', 'own', 'unknown']) {
    test(
      'unreadable cwd with $owner owner follows retention rule',
      () async {
        final old = Directory(
          '${fixture.path}/build/release-inputs/release-pub-cache-old',
        )..createSync(recursive: true);
        final process = Directory('${fixture.path}/proc/123')
          ..createSync(recursive: true);
        final files = _OwnershipFiles(process.parent.path, owner);
        final inputs = await prepare(files: files);
        addTearDown(inputs.dispose);
        expect(old.existsSync(), owner != 'foreign');
        if (owner == 'foreign') {
          expect(files.messages, isEmpty);
        } else {
          expect(
            files.messages.single,
            allOf(contains(old.path), contains('in-use check failed')),
          );
        }
      },
      skip: !Platform.isLinux,
    );
  }

  for (final reference in ['cwd', 'fd', 'maps', 'partial fd', 'partial maps']) {
    test(
      'readable foreign cwd with $reference retains cache',
      () async {
        final old = Directory(
          '${fixture.path}/build/release-inputs/release-pub-cache-old',
        )..createSync(recursive: true);
        final process = Directory('${fixture.path}/proc/123')
          ..createSync(recursive: true);
        Link(
          '${process.path}/cwd',
        ).createSync(reference == 'cwd' ? old.path : fixture.path);
        if (reference != 'partial fd') {
          Directory('${process.path}/fd').createSync();
        }
        if (reference == 'fd') {
          Link('${process.path}/fd/3').createSync('${old.path}/file');
        }
        if (reference != 'partial maps') {
          File('${process.path}/maps').writeAsStringSync(
            reference == 'maps'
                ? '1000-2000 r--p 00000000 00:00 123 ${old.path}/mapped\n'
                : '',
          );
        }
        final files = _OwnershipFiles(process.parent.path, 'foreign');
        final inputs = await prepare(files: files);
        addTearDown(inputs.dispose);
        expect(old.existsSync(), isTrue);
        expect(
          files.messages.single,
          allOf(
            contains(old.path),
            contains(
              reference.startsWith('partial')
                  ? 'in-use check failed'
                  : 'in use by pid 123',
            ),
          ),
        );
      },
      skip: !Platform.isLinux,
    );
  }

  for (final failure in [
    'cwd',
    'fd',
    'maps',
    'malformed maps',
    'birth',
    'start missing',
    'start malformed',
    'boot missing',
    'boot malformed',
    'ticks',
    '59',
    '60',
    '61',
    'self',
    'fd vanished',
    'fd recovered',
  ]) {
    test('own process timing safety: $failure', () async {
      final old = Directory(
        '${fixture.path}/build/release-inputs/release-pub-cache-old',
      )..createSync(recursive: true);
      final process = Directory(
        '${fixture.path}/proc/${failure == 'self' ? pid : 123}',
      )..createSync(recursive: true);
      final seconds = int.tryParse(failure) ?? 61;
      final files = _TimingFiles(
        process.parent.path,
        birth: ['birth', 'self'].contains(failure)
            ? null
            : (1000 + seconds) * 1000000000,
        ticks: failure == 'ticks' ? 0 : 100,
        fdMode: failure,
      );
      if (failure != 'start missing') {
        File('${process.path}/stat').writeAsStringSync(
          failure == 'start malformed'
              ? 'invalid'
              : '123 (name with ) spaces) S ${List.filled(18, '0').join(' ')} 10000',
        );
      }
      if (failure != 'boot missing') {
        File('${process.parent.path}/stat').writeAsStringSync(
          failure == 'boot malformed'
              ? 'btime invalid'
              : 'cpu 0 0 0\nbtime 900\n',
        );
      }
      if ([
        'fd',
        'maps',
        'malformed maps',
        'fd vanished',
        'fd recovered',
      ].contains(failure)) {
        Link('${process.path}/cwd').createSync(fixture.path);
        if (failure != 'fd') {
          Directory('${process.path}/fd').createSync();
        }
        if (failure.startsWith('fd ')) {
          Link('${process.path}/fd/3').createSync(fixture.path);
        }
        if (failure != 'maps') {
          File(
            '${process.path}/maps',
          ).writeAsStringSync(failure == 'malformed maps' ? 'invalid' : '');
        }
      }
      final inputs = await prepare(files: files);
      addTearDown(inputs.dispose);
      final keeps = ![
        'cwd',
        'fd',
        'maps',
        '60',
        '61',
        'self',
        'fd recovered',
      ].contains(failure);
      expect(old.existsSync(), keeps, reason: files.messages.join('\n'));
      if (keeps) {
        expect(
          files.messages.single,
          allOf(contains(old.path), contains('in-use check failed')),
        );
      } else {
        expect(files.messages, isEmpty);
      }
      if (failure.startsWith('fd ')) {
        expect(files.fdReads, 2);
      }
    }, skip: !Platform.isLinux);
  }

  test('vanished process directory does not block prune', () async {
    final old = Directory(
      '${fixture.path}/build/release-inputs/release-pub-cache-old',
    )..createSync(recursive: true);
    final proc = Directory('${fixture.path}/proc')..createSync();
    // A dangling entry recreates disappearance after the enumeration snapshot.
    Link('${proc.path}/123').createSync('${fixture.path}/vanished');
    final files = _ProcFiles(proc.path);
    final inputs = await prepare(files: files);
    addTearDown(inputs.dispose);
    expect(old.existsSync(), isFalse);
    expect(files.messages, isEmpty);
  }, skip: !Platform.isLinux);

  test(
    'EINVAL reading process owner keeps cache with a reason',
    () async {
      final old = Directory(
        '${fixture.path}/build/release-inputs/release-pub-cache-old',
      )..createSync(recursive: true);
      final process = Directory('${fixture.path}/proc/123')
        ..createSync(recursive: true);
      final files = _OwnershipFiles(
        process.parent.path,
        'unknown',
        ownerErrno: 22,
      );
      final inputs = await prepare(files: files);
      addTearDown(inputs.dispose);
      expect(old.existsSync(), isTrue, reason: files.messages.join('\n'));
      expect(
        files.messages.single,
        'release_cache_kept: ${old.path}: '
        'in-use check failed: owner unreadable (EINVAL)',
      );
    },
    skip: !Platform.isLinux,
  );

  test('failed prune reports one line and next preparation retries', () async {
    final stage = Directory('${fixture.path}/build/release-inputs')
      ..createSync(recursive: true);
    final old = Directory('${stage.path}/release-pub-cache-old')..createSync();
    final files = _FaultFiles(
      procRoot: (Directory('${fixture.path}/empty-proc')..createSync()).path,
      pruneFailure: true,
    );
    final inputs = await prepare(files: files);
    expect(inputs.cache.existsSync(), isTrue);
    expect(old.existsSync(), isTrue);
    expect(
      files.messages.single,
      allOf(contains(old.path), contains('prune sentinel')),
    );
    // Simulate process exit while keeping the successful configuration/cache.
    await inputs.releaseCheckoutForTesting();
    final next = await prepare();
    addTearDown(next.dispose);
    expect(old.existsSync(), isFalse);
    expect(inputs.cache.existsSync(), isFalse);
    expect(next.cache.existsSync(), isTrue);
  });
}

class _FaultFiles extends ReleaseInputFiles {
  _FaultFiles({
    required this.procRoot,
    this.snapshotFailure = false,
    this.restoreFailure = false,
    this.pruneFailure = false,
  });
  final bool snapshotFailure;
  final bool restoreFailure;
  final bool pruneFailure;
  @override
  final String procRoot;

  final messages = <String>[];
  @override
  List<int>? snapshot(File file) {
    if (snapshotFailure) throw const FileSystemException('snapshot sentinel');
    return super.snapshot(file);
  }

  @override
  void restore(File file, List<int>? bytes) {
    super.restore(file, bytes);
    if (restoreFailure && file.path.endsWith('package_graph.json')) {
      throw const FileSystemException('restore sentinel');
    }
  }

  @override
  void remove(FileSystemEntity entry) {
    if (pruneFailure) throw const FileSystemException('prune sentinel');
    super.remove(entry);
  }

  @override
  void report(String message) => messages.add(message);
}

class _ProcFiles extends ReleaseInputFiles {
  _ProcFiles(this.procRoot);
  @override
  final String procRoot;
  final messages = <String>[];
  @override
  void report(String message) => messages.add(message);
}

class _FixturePrepares {
  _FixturePrepares(this.fixture);

  final Directory fixture;
  final _pending = <Future<void>, String>{};
  final _inputs = <(ReleaseInputs, String)>[];
  bool _settling = false;
  bool _settlementExpired = false;
  bool holderMayWrite = false;

  Future<ReleaseInputs> track(Future<ReleaseInputs> operation, String? phase) {
    final name = phase ?? 'prepare';
    // Observe the original future so a caller deadline cannot lose its result.
    late final Future<void> settlement;
    settlement = operation
        .then<void>((inputs) async {
          if (_settlementExpired) {
            await _fixtureWait(inputs.dispose(), '$name disposal');
          } else if (phase != null || _settling) {
            _inputs.add((inputs, name));
          }
        }, onError: (Object _) {})
        .whenComplete(() {
          _pending.remove(settlement);
        });
    _pending[settlement] = name;
    return operation;
  }

  Future<void> settle() async {
    _settling = true;
    var pendingPhases = '';
    await Future.wait(_pending.keys.toList()).timeout(
      _fixtureWaitTimeout,
      onTimeout: () {
        pendingPhases = _pending.values.join(', ');
        _settlementExpired = pendingPhases.isNotEmpty;
        return [];
      },
    );
    try {
      await Future.wait([
        for (final (inputs, phase) in _inputs)
          _fixtureWait(inputs.dispose(), '$phase disposal'),
      ]);
    } finally {
      if (_settlementExpired) {
        fail(
          'Prepare still pending after 10 s ($pendingPhases). '
          'Kept fixture at ${fixture.path}.',
        );
      }
      if (holderMayWrite) {
        fail(
          'Holder exit is still unconfirmed. Kept fixture at ${fixture.path}.',
        );
      }
    }
  }
}

Future<T> _fixtureWait<T>(
  Future<T> future,
  String description, [
  Duration timeout = _fixtureWaitTimeout,
]) => future.timeout(
  timeout,
  onTimeout: () => throw TimeoutException(description, timeout),
);

Future<int> _waitForHolderExit(Process holder) => holder.exitCode.timeout(
  _fixtureWaitTimeout,
  onTimeout: () => fail('holder did not exit 10 s after SIGKILL'),
);

Future<bool> _waitForConsumerExit(int pid) async {
  final timeout = _consumerLifetime + const Duration(seconds: 15);
  const pollStep = Duration(milliseconds: 20);
  final clock = Stopwatch()..start();
  final stat = File('/proc/$pid/stat');
  while (true) {
    try {
      final contents = stat.readAsStringSync();
      // The command name can contain spaces and parentheses.
      final close = contents.lastIndexOf(')');
      if (close >= 0 && contents.startsWith(' Z ', close + 1)) return true;
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      if (code == 2 || code == 3) return true; // ENOENT or ESRCH
      fail('Cannot read ${stat.path} to confirm exit: OS error code $code');
    }
    final remaining = timeout - clock.elapsed;
    if (remaining <= Duration.zero) {
      fail('missing exit evidence, consumer pid $pid');
    }
    await Future<void>.delayed(remaining < pollStep ? remaining : pollStep);
  }
}

Future<void> _waitForChildProcExit(int childPid) async {
  final entry = Directory('/proc/$childPid');
  // Exit status can arrive while the kernel still exposes the proc entry.
  await Stream<void>.periodic(const Duration(milliseconds: 10))
      .asyncMap((_) async {
        try {
          await entry.resolveSymbolicLinks();
          return false;
        } on FileSystemException catch (error) {
          if (error.osError?.errorCode == 2) return true; // ENOENT
          rethrow;
        }
      })
      .where((gone) => gone)
      .timeout(
        _childProcExitTimeout,
        onTimeout: (sink) => sink.addError(
          TestFailure(
            'child /proc entry still present after '
            '${_childProcExitTimeout.inSeconds}s',
          ),
        ),
      )
      .first;
}

Directory _privateProcView(
  Directory fixture, {
  int? childPid,
  _ProcFiles? source,
}) {
  final checkout = Directory.current.resolveSymbolicLinksSync();
  final fixturePath = fixture.resolveSymbolicLinksSync();
  final parent = p.isWithin(checkout, fixturePath)
      ? Directory('/tmp')
      : fixture;
  final view = parent.createTempSync('release-proc-view-');
  addTearDown(() => view.deleteSync(recursive: true));
  expect(p.isWithin(checkout, view.resolveSymbolicLinksSync()), isFalse);
  final files = source ?? _ProcFiles('/proc');
  Link('${view.path}/stat').createSync('${files.procRoot}/stat');
  final ownUid = files.currentUserId;
  for (final entry in Directory(files.procRoot).listSync(followLinks: false)) {
    final name = p.basename(entry.path);
    final entryPid = int.tryParse(name);
    if (entryPid == null) continue;
    if (entryPid != pid && entryPid != childPid) {
      try {
        if (files.processOwnerUid(entry.path) == ownUid) continue;
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode == 2) continue;
        rethrow;
      }
      // Keep only foreign entries the release scan can skip at the cwd check.
      try {
        files.processLinkTarget('${entry.path}/cwd');
        continue;
      } on FileSystemException catch (error) {
        if (error.osError?.errorCode != 13) continue; // EACCES
      }
    }
    Link('${view.path}/$name').createSync(entry.path);
  }
  return view;
}

Directory _noiseProcView(Directory fixture, int noisePid) {
  final checkout = Directory.current.resolveSymbolicLinksSync();
  final fixturePath = fixture.resolveSymbolicLinksSync();
  final parent = p.isWithin(checkout, fixturePath)
      ? Directory('/tmp')
      : fixture;
  final view = parent.createTempSync('release-proc-noise-view-');
  addTearDown(() => view.deleteSync(recursive: true));
  expect(p.isWithin(checkout, view.resolveSymbolicLinksSync()), isFalse);
  Link('${view.path}/stat').createSync('/proc/stat');
  for (final process in [pid, noisePid]) {
    Link('${view.path}/$process').createSync('/proc/$process');
  }
  return view;
}

int _procStartTicks(String process) {
  final stat = File('$process/stat').readAsStringSync();
  // The command name can contain spaces and parentheses.
  final fields = stat
      .substring(stat.lastIndexOf(')') + 1)
      .trim()
      .split(RegExp(r'\s+'));
  return int.parse(fields[19]); // Field 22, after skipping PID and command.
}

Future<int?> _startProcNoise(
  String label,
  String script, {
  List<String> arguments = const [],
  File? stdinFile,
}) async {
  final process = await Process.start(
    stdinFile == null ? 'timeout' : '/bin/sh',
    [
      if (stdinFile != null) ...[
        '-c',
        'exec timeout "\$@" < "\$0"',
        stdinFile.path,
      ],
      '--kill-after=1s',
      '119s',
      'python3',
      '-I',
      '-B',
      '-c',
      script,
      label,
      ...arguments,
    ],
  );
  final errors = process.stderr.transform(utf8.decoder).join();
  int? childPid;
  var missingPython = false;
  void checkChildExit() {
    if (childPid != null) {
      expect(
        Directory('/proc/$childPid').existsSync(),
        isFalse,
        reason: 'Python child PID $childPid survived timeout teardown',
      );
    }
  }

  addTearDown(() async {
    Object? firstError;
    StackTrace? firstStack;
    try {
      process.kill(); // timeout forwards SIGTERM to the child.
      await _fixtureWait(process.exitCode, '$label churner exit');
      checkChildExit();
    } catch (error, stack) {
      firstError = error;
      firstStack = stack;
    }
    try {
      await _fixtureWait(errors, '$label churner stderr EOF');
    } finally {
      if (firstError != null) {
        Error.throwWithStackTrace(firstError, firstStack!);
      }
    }
    if (!missingPython) expect(await errors, isEmpty);
  });
  final ready = await process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .cast<String?>()
      .firstWhere((_) => true, orElse: () => null)
      .timeout(const Duration(seconds: 10));
  if (ready == null) {
    final exit = await _fixtureWait(process.exitCode, '$label churner exit');
    // GNU timeout uses 127 when it cannot find the command to run.
    if (exit == 127) {
      missingPython = true;
      markTestSkipped('python3 is unavailable on PATH');
      return null;
    }
    final stderr = await _fixtureWait(errors, '$label churner stderr EOF');
    fail('$label exited before readiness (exit $exit): $stderr');
  }
  final (pidText, status) = switch (ready.indexOf(' ')) {
    -1 => (ready, null),
    final space => (ready.substring(0, space), ready.substring(space + 1)),
  };
  final pythonPid = int.parse(pidText);
  childPid = pythonPid;
  if (status != null) {
    expect(status, startsWith('PR_SET_DUMPABLE '));
    markTestSkipped(status);
    return null;
  }
  return pythonPid;
}

class _ChurningProcFiles extends _ProcFiles {
  _ChurningProcFiles(
    super.procRoot,
    int childPid,
    this.cue, {
    required this.cachePath,
  }) : watchedFd = '$procRoot/$childPid/fd/8' {
    final boot = File(
      '$procRoot/stat',
    ).readAsLinesSync().singleWhere((line) => line.startsWith('btime '));
    final bootSeconds = int.parse(boot.substring('btime '.length));
    final startTicks = _procStartTicks('$procRoot/$childPid');
    // Put the fixture birth at least 60 seconds after the real process start.
    final startUpperBound = bootSeconds + startTicks ~/ clockTicksPerSecond + 1;
    _cacheBirth = (startUpperBound + 60) * 1000000000;
  }

  final File cue;
  final String watchedFd;
  final String cachePath;
  late final int _cacheBirth;
  int missingReads = 0;

  @override
  int? cacheBirthTimeNanoseconds(String path) =>
      path == cachePath ? _cacheBirth : super.cacheBirthTimeNanoseconds(path);

  @override
  String processLinkTarget(String path) {
    if (path != watchedFd) return super.processLinkTarget(path);
    if (missingReads == 0) {
      // The scanner has listed this descriptor. Let the child close it before
      // the first readlink. Its churn loop only reuses lower descriptors.
      final wait = Stopwatch()..start();
      // This synchronous scanner cannot flush an IOSink while it waits.
      cue.writeAsStringSync('1', mode: FileMode.append);
      while (Link(path).existsSync()) {
        if (wait.elapsed >= const Duration(seconds: 10)) {
          throw StateError('File churner did not close its descriptor');
        }
        sleep(const Duration(milliseconds: 1));
      }
    }
    try {
      return super.processLinkTarget(path);
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 2) missingReads++;
      rethrow;
    }
  }
}

class _OwnershipFiles extends _ProcFiles {
  _OwnershipFiles(super.procRoot, this.owner, {this.ownerErrno = 13});
  final String owner;
  final int ownerErrno;
  @override
  int get currentUserId => 1234;
  @override
  int processOwnerUid(String path) {
    if (owner == 'unknown') {
      throw FileSystemException(
        'stat denied',
        path,
        OSError('stat failed', ownerErrno),
      );
    }
    return owner == 'own' ? 1234 : 4321;
  }
}

class _TimingFiles extends _OwnershipFiles {
  _TimingFiles(
    String root, {
    required this.birth,
    required this.ticks,
    required this.fdMode,
  }) : super(root, 'own');
  final int? birth;
  final int ticks;
  final String fdMode;
  int fdReads = 0;
  @override
  int? cacheBirthTimeNanoseconds(String path) => birth;
  @override
  int get clockTicksPerSecond => ticks;
  @override
  String processLinkTarget(String path) {
    if (path.endsWith('/fd/3')) {
      fdReads++;
      if (fdMode == 'fd vanished' || fdReads == 1) {
        throw FileSystemException(
          'vanished fd',
          path,
          const OSError('missing', 2),
        );
      }
    }
    return Link(path).targetSync();
  }
}
