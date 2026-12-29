// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/agent/browser/playwright_browser_process.dart';

void main() {
  group('Linux private process transport', () {
    late PlaywrightBrowserProcess process;
    late Directory root;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('browser-process-owner-');
      process = PlaywrightBrowserProcess(
        paths: PlaywrightBrowserPaths(
          node: '/usr/bin/python3',
          driver: File('test/fixtures/browser/process_peer.py').absolute.path,
          chromium: '/unused-in-protocol-fixture',
        ),
        ownerDirectory: () async => Directory('${root.path}/native-owners'),
        authorize: (_, {required navigation}) async => 'blocked_url_host',
      );
    });
    tearDown(() async {
      await process.close();
      await root.delete(recursive: true);
    });

    Future<(Directory, File, Map<String, dynamic>)> completedRecord() async {
      await process.prepare();
      await process.close();
      final ledger = Directory('${root.path}/native-owners');
      final file = File('${ledger.path}/slot-0.json');
      final record = (jsonDecode(await file.readAsString()) as Map)
          .cast<String, dynamic>();
      expect(record['version'], 2);
      expect(record['closed'], isTrue);
      expect(record['cgroup'], isNotNull);
      expect(record['stage'], isNotNull);
      return (ledger, file, record);
    }

    PlaywrightBrowserProcess nextProcess(Directory ledger) =>
        PlaywrightBrowserProcess(
          paths: process.paths,
          ownerDirectory: () async => ledger,
          authorize: (_, {required navigation}) async => 'blocked_url_host',
        );

    for (final staleBoot in [true, false]) {
      test('completed v2 admits with ${staleBoot ? 'old boot' : 'live parent'} '
          'and leaves replacements untouched', () async {
        final (ledger, file, current) = await completedRecord();
        final record = staleBoot
            ? (jsonDecode(
                        await File(
                          'test/unit/services/agent/browser/'
                          'playwright_browser_process_stale_v2.json',
                        ).readAsString(),
                      )
                      as Map)
                  .cast<String, dynamic>()
            : current;
        // Only the ledger identity changes when moving the saved fixture.
        record['root'] = current['root'];
        await file.writeAsString(jsonEncode(record), flush: true);
        final replacement = await Directory(
          '${ledger.path}/unbound-browser-stage-${record['token']}',
        ).create();
        final sentinel = File('${replacement.path}/foreign');
        await sentinel.writeAsString('keep');
        for (var attempt = 0; attempt < 2; attempt++) {
          await PlaywrightBrowserProcess.recoverRetiredOwners(ledger);
          expect(jsonDecode(await file.readAsString()), record);
        }
        final next = nextProcess(ledger);
        try {
          await next.prepare();
          final admitted = jsonDecode(await file.readAsString()) as Map;
          expect(admitted['token'], isNot(record['token']));
          expect(admitted['slot'], 0);
          expect(await sentinel.readAsString(), 'keep');
        } finally {
          await next.close();
        }
      });
    }

    for (final emptyStage in [true, false]) {
      test('unknown stage identity skips slot, empty=$emptyStage', () async {
        final (ledger, file, record) = await completedRecord();
        final stage = await Directory(
          '${ledger.path}/unbound-browser-stage-${record['token']}',
        ).create();
        if (!emptyStage) {
          await File('${stage.path}/foreign').writeAsString('keep');
        }
        record
          ..['parentPid'] = 2147483647
          ..['parentBirth'] = '1'
          ..['stageCreated'] = false
          ..['stage'] = null
          ..['stageRemoved'] = false
          ..['closed'] = false;
        await file.writeAsString(jsonEncode(record), flush: true);
        for (var attempt = 0; attempt < 2; attempt++) {
          final next = nextProcess(ledger);
          try {
            await next.prepare();
            expect(await File('${ledger.path}/slot-1.json').exists(), isTrue);
            expect(await stage.exists(), isTrue);
            final retained = jsonDecode(await file.readAsString()) as Map;
            expect(retained['closed'], isFalse);
            expect(retained['stage'], isNull);
            if (!emptyStage) {
              expect(
                await File('${stage.path}/foreign').readAsString(),
                'keep',
              );
            }
          } finally {
            await next.close();
          }
        }
      });
    }

    test('live parent refusal leaves record and resources untouched', () async {
      final (ledger, file, record) = await completedRecord();
      record['closed'] = false;
      final original = jsonEncode(record);
      await file.writeAsString(original, flush: true);
      final stage = await Directory(
        '${ledger.path}/unbound-browser-stage-${record['token']}',
      ).create();
      final sentinel = File('${stage.path}/foreign');
      await sentinel.writeAsString('keep');
      final next = nextProcess(ledger);
      try {
        await expectLater(
          next.prepare(),
          throwsA(isA<BrowserSessionException>()),
        );
        expect(await file.readAsString(), original);
        expect(await sentinel.readAsString(), 'keep');
      } finally {
        await next.close();
      }
    });

    test(
      'restart retains selected-ancestor cgroup created before identity',
      () async {
        final (ledger, file, record) = await completedRecord();
        final target = Directory(record['cgroupPath'] as String);
        expect(await target.exists(), isFalse);
        // The fixture creates only the exact empty UUID child selected by the
        // original producer, then persists the actual pre-stat crash record.
        await target.create();
        try {
          record
            ..['parentPid'] = 2147483647
            ..['parentBirth'] = '1'
            ..['cgroupCreated'] = false
            ..['cgroup'] = null
            ..['cgroupRemoved'] = false
            ..['stageCreateIntent'] = false
            ..['stageCreated'] = false
            ..['stage'] = null
            ..['stageRemoved'] = false
            ..['closed'] = false;
          await file.writeAsString(jsonEncode(record), flush: true);
          await expectLater(
            PlaywrightBrowserProcess.recoverRetiredOwners(ledger),
            throwsA(isA<FileSystemException>()),
          );
          expect(
            await target.exists(),
            isTrue,
            reason: 'path/nonce cannot authorize deletion',
          );
          final retained = jsonDecode(await file.readAsString()) as Map;
          expect(retained['cgroupPath'], target.path);
          expect(retained['cgroupCreateIntent'], isTrue);
          expect(retained['cgroup'], isNull);
          expect(retained['closed'], isFalse);
        } finally {
          // Independent fixture authority owns this never-populated mkdir.
          // Production recovery remains in debt until this test process retires.
          expect(
            (await File('${target.path}/cgroup.procs').readAsString()).trim(),
            isEmpty,
          );
          await target.delete();
        }
      },
    );

    test('restart retains stage created before durable identity', () async {
      final (ledger, file, record) = await completedRecord();
      final target = await Directory(
        '${ledger.path}/unbound-browser-stage-${record['token']}',
      ).create();
      final sentinel = File('${target.path}/fixture-owned-bytes');
      await sentinel.writeAsString('retained fixture');
      record
        ..['parentPid'] = 2147483647
        ..['parentBirth'] = '1'
        ..['stageCreated'] = false
        ..['stage'] = null
        ..['stageRemoved'] = false
        ..['closed'] = false;
      await file.writeAsString(jsonEncode(record), flush: true);
      await expectLater(
        PlaywrightBrowserProcess.recoverRetiredOwners(ledger),
        throwsA(isA<FileSystemException>()),
      );
      expect(await sentinel.readAsString(), 'retained fixture');
      final retained = jsonDecode(await file.readAsString()) as Map;
      expect(retained['stageCreateIntent'], isTrue);
      expect(retained['stage'], isNull);
      expect(retained['closed'], isFalse);
    });

    test(
      'ambiguous legacy closed record cannot certify a reusable slot',
      () async {
        final (ledger, file, record) = await completedRecord();
        record
          ..['version'] = 1
          ..remove('cgroupCreateIntent')
          ..remove('stageCreateIntent')
          ..['cgroupCreated'] = false
          ..['stageCreated'] = false
          ..['cgroup'] = null
          ..['stage'] = null;
        final original = jsonEncode(record);
        await file.writeAsString(original, flush: true);
        await expectLater(
          PlaywrightBrowserProcess.recoverRetiredOwners(ledger),
          throwsA(
            isA<FileSystemException>().having(
              (error) => error.message,
              'categorical legacy refusal',
              'Browser record readRecord_record_legacy_creation_unknown failed',
            ),
          ),
        );
        expect(await file.readAsString(), original);
      },
    );

    test(
      'fully identified retired production record permits clean restart',
      () async {
        final (ledger, file, original) = await completedRecord();
        await PlaywrightBrowserProcess.recoverRetiredOwners(ledger);
        final recovered = jsonDecode(await file.readAsString()) as Map;
        expect(recovered['closed'], isTrue);
        expect(recovered['cgroup'], original['cgroup']);
        expect(recovered['stage'], original['stage']);
        expect(
          await Directory(original['cgroupPath'] as String).exists(),
          isFalse,
        );
        expect(
          await Directory(
            '${ledger.path}/unbound-browser-stage-${original['token']}',
          ).exists(),
          isFalse,
        );
      },
    );

    test('authorization bypasses a pending command', () async {
      expect(await process.request('authorize'), isFalse);
      expect(await process.request('echo', {'number': 7}), {'number': 7});
    });

    test('child error text is replaced by a fixed public error code', () async {
      await expectLater(
        process.request('remote_error'),
        throwsA(
          isA<BrowserSessionException>().having(
            (e) => e.errorType,
            'safe code',
            'browser_engine_unavailable',
          ),
        ),
      );
      expect(await process.request('stderr'), isTrue);
    });

    for (final method in ['malformed', 'oversized']) {
      test('$method output fails pending calls and closes the peer', () async {
        await expectLater(
          process.request(method),
          throwsA(isA<BrowserSessionException>()),
        );
        await expectLater(
          process.request('echo'),
          throwsA(isA<BrowserSessionException>()),
        );
      });
    }

    test('command size limit applies before writing to the child', () async {
      await expectLater(
        process.request('echo', {'value': 'x' * (256 * 1024)}),
        throwsA(isA<BrowserSessionException>()),
      );
      expect(await process.request('echo', {'small': true}), {'small': true});
    });

    test('close interrupts a pending command and reaps the child', () async {
      final pid = await process.request('pid') as int;
      final pending = expectLater(
        process.request('wait'),
        throwsA(isA<BrowserSessionException>()),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await process.close();
      await pending;
      expect(Directory('/proc/$pid').existsSync(), isFalse);
      await process.close();
    });

    test('close racing process startup also reaps the child', () async {
      final pending = expectLater(
        process.request('pid'),
        throwsA(isA<BrowserSessionException>()),
      );
      await process.close();
      await pending;
    });

    test('prepare admits actual membership before any command', () async {
      await process.prepare();
      final pid = await process.request('pid') as int;
      final owner = await process.request('ownership') as Map;
      expect(
        await File('/proc/$pid/cgroup').readAsString(),
        '0::${(owner['cgroup'] as String).substring('/sys/fs/cgroup'.length)}\n',
      );
      expect(await Directory(owner['stage'] as String).exists(), isTrue);
      await process.close();
      expect(await Directory(owner['stage'] as String).exists(), isFalse);
      expect(await Directory(owner['cgroup'] as String).exists(), isFalse);
    });

    test('oversized stage refuses cleanup without deleting any files', () async {
      final owner = await process.request('ownership') as Map;
      final stage = Directory(owner['stage'] as String);
      final candidates = <File>[];
      for (var index = 0; index < 33; index++) {
        final name =
            '00000000-0000-0000-0000-${index.toRadixString(16).padLeft(12, '0')}';
        final file = File('${stage.path}/$name');
        await file.writeAsString('synthetic retained bytes');
        candidates.add(file);
      }
      try {
        await expectLater(process.close(), throwsA(isA<FileSystemException>()));
        expect(await Directory(owner['cgroup'] as String).exists(), isFalse);
        for (final file in candidates) {
          expect(await file.readAsString(), 'synthetic retained bytes');
        }
      } finally {
        // Correct only this fixture's extra candidate, then retry the same
        // retained owner. Admission never substitutes a different resource.
        await candidates.last.delete();
        await process.close();
      }
      expect(await stage.exists(), isFalse);
    });

    test('symlink stage refuses cleanup and preserves its target', () async {
      final owner = await process.request('ownership') as Map;
      final stage = Directory(owner['stage'] as String);
      final target = File('${root.path}/synthetic-external-target');
      await target.writeAsString('synthetic retained bytes');
      final link = Link('${stage.path}/00000000-0000-0000-0000-000000000001');
      await link.create(target.path);
      try {
        await expectLater(process.close(), throwsA(isA<FileSystemException>()));
        expect(await target.readAsString(), 'synthetic retained bytes');
        expect(await link.exists(), isTrue);
      } finally {
        await link.delete();
        await process.close();
      }
      expect(await stage.exists(), isFalse);
      expect(await target.readAsString(), 'synthetic retained bytes');
    });

    test(
      'stage replacement retains exact debt until original inode returns',
      () async {
        final owner = await process.request('ownership') as Map;
        final stage = Directory(owner['stage'] as String);
        final original = await stage.rename(
          '${root.path}/synthetic-original-stage',
        );
        await stage.create();
        final foreign = File(
          '${stage.path}/00000000-0000-0000-0000-000000000001',
        );
        await foreign.writeAsString('synthetic replacement bytes');
        try {
          await expectLater(
            process.close(),
            throwsA(isA<FileSystemException>()),
          );
          expect(await foreign.readAsString(), 'synthetic replacement bytes');
          expect(await original.exists(), isTrue);
          expect(await Directory(owner['cgroup'] as String).exists(), isFalse);
        } finally {
          await stage.rename('${root.path}/synthetic-foreign-stage');
          await original.rename(stage.path);
          await process.close();
        }
        expect(await stage.exists(), isFalse);
        expect(
          await File(
            '${root.path}/synthetic-foreign-stage/${foreign.uri.pathSegments.last}',
          ).readAsString(),
          'synthetic replacement bytes',
        );
      },
    );

    const hardHelperDeath =
        'hard helper death retains escaped writers until kernel join';
    test(hardHelperDeath, () async {
      final pid = await process.request('pid') as int;
      final owner = await process.request('ownership') as Map;
      final escaped = await process.request('escaped_writer') as Map;
      final escapedPid = escaped['pid'] as int;
      final file = File(escaped['path'] as String);
      expect(await file.length(), greaterThan(0));
      expect(
        await File('/proc/$escapedPid/cgroup').readAsString(),
        await File('/proc/$pid/cgroup').readAsString(),
      );
      final helperStat = File('/proc/$pid/stat');
      Future<({String birth, String state})?> readHelperStat() async {
        try {
          final stat = await helperStat.readAsString();
          // After the last parenthesis, the suffix starts at field 3.
          final fields = stat.split(')').last.trim().split(' ');
          return (birth: fields[19], state: fields[0]);
        } on FileSystemException catch (error) {
          // A reaped PID can yield ENOENT at open or ESRCH at read.
          if (error.osError?.errorCode case 2 || 3) return null;
          rethrow;
        }
      }

      final helperBirth = (await readHelperStat())!.birth;
      await expectLater(
        process.request('exit_abruptly'),
        throwsA(isA<BrowserSessionException>()),
      );
      // Transport failure can precede the original helper's terminal state.
      final elapsed = Stopwatch()..start();
      var helper = await readHelperStat();
      while (helper?.birth == helperBirth &&
          helper?.state != 'Z' &&
          elapsed.elapsed < const Duration(seconds: 3)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        helper = await readHelperStat();
      }
      expect(helper?.birth != helperBirth || helper?.state == 'Z', isTrue);
      expect(await file.exists(), isTrue);
      final size = await file.length();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(await file.length(), greaterThan(size));
      await process.close();
      expect(await file.exists(), isFalse);
      expect(await Directory(owner['cgroup'] as String).exists(), isFalse);
      final stat = File('/proc/$escapedPid/stat');
      if (await stat.exists()) {
        // An orphan zombie cannot write; kernel populated=0 is the authority.
        expect(
          (await stat.readAsString()).split(')').last.trim().split(' ').first,
          'Z',
        );
      }
    });
  }, skip: !Platform.isLinux);
}
