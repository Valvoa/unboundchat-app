// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';

const _child = 'test/fixtures/private_file_native_consumer_child.dart';

Future<({int code, String output, String errors})> _run(
  String arguments,
) async {
  final child = await Process.start('dart', ['run', _child, arguments]);
  final output = child.stdout.transform(utf8.decoder).join();
  final errors = child.stderr.transform(utf8.decoder).join();
  await child.stdin.close();
  final code = await child.exitCode;
  return (code: code, output: await output, errors: await errors);
}

void main() {
  late Directory root;
  late Map<String, Object?> values;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('native-fixture-failures-');
    values = {
      'manifest': '${root.path}/manifest.sqlite',
      'plain': '${root.path}/.private-guest-fixture.plain',
      'lock': '${root.path}/.private-guest-consumer-0.lock',
      'namespace': 'guest',
      'operation': 'fixture',
      'lease': 'consumer_0_fixture',
      'nonce': 'fixture',
      'generation': 1,
      'object': 'fixture',
      'revision': 1,
      'length': 0,
    };
  });
  tearDown(() => root.delete(recursive: true));

  for (final fault in [
    (stage: 'arguments', code: 75),
    (stage: 'slotLock', code: 81),
    (stage: 'pathRefused', code: 74),
    (stage: 'manifestOpen', code: 83),
    (stage: 'manifestQuery', code: 84),
    (stage: 'admissionRefused', code: 93),
    (stage: 'brokerLock', code: 76),
    (stage: 'brokerChildExit', code: 97),
  ]) {
    test(
      'native fixture names ${fault.stage} with code ${fault.code}',
      () async {
        switch (fault.stage) {
          case 'slotLock':
            values['lock'] = '${root.path}/missing/slot.lock';
          case 'pathRefused':
            values['lease'] = 'wrong';
          case 'manifestQuery':
            final db = sqlite3.open(values['manifest'] as String);
            db.close();
          case 'admissionRefused':
            values['waitBeforeAcquire'] = true;
          case 'brokerLock':
            values['broker'] = true;
            values['namespaceLock'] = '${root.path}/missing/broker.lock';
          case 'brokerChildExit':
            values['broker'] = true;
            values['namespaceLock'] = '${root.path}/broker.lock';
            values['lock'] = '${root.path}/missing/slot.lock';
        }
        final result = await _run(
          fault.stage == 'arguments' ? '{' : jsonEncode(values),
        );
        expect(result.code, fault.code, reason: result.errors);
        expect(result.output, contains('failure:${fault.stage}'));
        expect(result.errors, contains('fixture-error stage=${fault.stage}'));
        expect(result.errors, isNot(contains('Unhandled exception:')));
        if (fault.stage == 'brokerChildExit') {
          expect(result.errors, contains('Native fixture child exited (81)'));
          expect(result.errors, contains('fixture-error stage=slotLock'));
        }
      },
    );
  }

  for (final broker in [false, true]) {
    test(
      'native fixture names ${broker ? 'broker' : 'slot'} contention',
      () async {
        values['broker'] = broker;
        values['namespaceLock'] = '${root.path}/broker.lock';
        final lock = await OwnedFileLock.tryAcquire(
          File(values[broker ? 'namespaceLock' : 'lock'] as String),
        );
        expect(lock, isNotNull);
        try {
          final result = await _run(jsonEncode(values));
          expect(result.code, broker ? 96 : 73, reason: result.errors);
          expect(
            result.output,
            contains('failure:${broker ? 'brokerBusy' : 'slotBusy'}'),
          );
        } finally {
          await lock!.close();
        }
      },
    );
  }
}
