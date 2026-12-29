// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';
import 'package:unboundchat/services/agent/code/code_sandbox_process_owner.dart';
import 'package:unboundchat/services/agent/code/fixed_pdf_parser.dart';
import 'package:unboundchat/services/agent/code/playwright_code_sandbox.dart';

bool _sameBirth(int pid, String birth) {
  try {
    final text = File('/proc/$pid/stat').readAsStringSync();
    return text.substring(text.lastIndexOf(')') + 2).split(' ')[19] == birth;
  } on FileSystemException catch (error) {
    if (error.osError?.errorCode == 2 || error.osError?.errorCode == 3) {
      return false;
    }
    rethrow;
  }
}

Future<void> _stopFixture(Map<String, dynamic> receipt) async {
  await Process.run('/usr/bin/systemctl', [
    '--user',
    'stop',
    receipt['unit'] as String,
  ]);
  for (final role in ['guardian', 'wrapper']) {
    final pid = receipt['${role}Pid'] as int;
    if (_sameBirth(pid, receipt['${role}Birth'] as String)) {
      Process.killPid(pid, ProcessSignal.sigkill);
    }
  }
  final wait = Stopwatch()..start();
  for (final role in ['guardian', 'wrapper']) {
    while (_sameBirth(
      receipt['${role}Pid'] as int,
      receipt['${role}Birth'] as String,
    )) {
      if (wait.elapsed > const Duration(seconds: 10)) {
        throw StateError('Recorded fixture process did not retire: $role');
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMessageHandler('flutter/assets', (message) async {
          final path = utf8.decode(
            message!.buffer.asUint8List(
              message.offsetInBytes,
              message.lengthInBytes,
            ),
          );
          return ByteData.sublistView(await File(path).readAsBytes());
        });
  });
  final node = Platform.environment['UNBOUND_TEST_NODE'];
  for (final outcome in ['unknown', 'deadline', 'reported-deadline']) {
    test(
      'repair joins a stuck guardian and wrapper after $outcome',
      () async {
        final owner = await CodeSandboxProcessOwner.start(
          node: node!,
          guardian: File(
            'linux/browser/test/fixtures/retirement_guardian.mjs',
          ).absolute.path,
          lifetime: const Duration(seconds: 40),
        );
        final receipt = owner.receipt!;
        final empty = Completer<void>();
        final subscription = owner.messages.listen(
          (data) {
            if (data['empty'] == true) empty.complete();
          },
          onError: (Object error) {
            // close's typed unknown outcome is asserted below.
          },
        );
        addTearDown(() async {
          await subscription.cancel();
          // The red run also stops and joins only its exact fixture processes.
          await _stopFixture(receipt);
        });
        owner.send({'id': 1, 'code': outcome});
        await empty.future.timeout(const Duration(seconds: 10));
        expect(Directory(receipt['cgroup'] as String).existsSync(), false);
        await expectLater(
          owner.close(),
          throwsA(
            outcome == 'reported-deadline'
                ? isA<TimeoutException>().having(
                    (error) => error.message,
                    'remote timeout remains distinct',
                    'Native retirement remains unproved.',
                  )
                : outcome == 'deadline'
                ? isA<TimeoutException>()
                : isA<CodeSandboxOwnershipException>(),
          ),
        );
        await owner.actualRetirement.timeout(const Duration(seconds: 20));
        for (final role in ['guardian', 'wrapper']) {
          expect(
            _sameBirth(
              receipt['${role}Pid'] as int,
              receipt['${role}Birth'] as String,
            ),
            false,
            reason: 'repair must join the recorded $role',
          );
        }
        // A prior unknown/deadline must not poison the later proved close.
        await owner.close();
      },
      timeout: const Timeout(Duration(seconds: 60)),
      skip: !Platform.isLinux || node == null,
    );
  }
  test(
    'fixed PDF handle follows actual repair after an unknown close',
    () async {
      final root = await Directory.systemTemp.createTemp('pdf-retirement-');
      final fixture = await File(
        'linux/browser/test/fixtures/retirement_guardian.mjs',
      ).readAsString();
      final source = File('linux/browser/code_process_owner.mjs').absolute.uri;
      await File('${root.path}/code_process_owner.mjs').writeAsString(
        fixture.replaceFirst('../../code_process_owner.mjs', '$source'),
      );
      CodeSandboxProcessOwner? original;
      StreamSubscription<Map<String, dynamic>>? subscription;
      final empty = Completer<void>();
      final backend = PlaywrightCodeSandbox(
        paths: PlaywrightCodePaths(
          node: node!,
          helper: '${root.path}/sandbox.mjs',
          chromium: 'unused-in-retirement-fixture',
        ),
        onOwnerReady: (owner) async {
          original = owner;
          subscription = owner.messages.listen(
            (data) {
              if (data['empty'] == true) empty.complete();
            },
            onError: (Object error) {
              // The PDF call reports typed cleanup debt below.
            },
          );
          owner.send({'id': 1, 'code': 'unknown'});
          await empty.future.timeout(const Duration(seconds: 10));
          throw StateError('controlled refusal after empty native unit');
        },
      );
      addTearDown(() async {
        await subscription?.cancel();
        final receipt = original?.receipt;
        if (receipt != null) await _stopFixture(receipt);
        await root.delete(recursive: true);
      });
      CodeNativeCleanupDebt? debt;
      try {
        await backend.readPdfText(FixedPdfRequest(bytes: Uint8List(0)));
      } on CodeNativeCleanupDebt catch (error) {
        debt = error;
      }
      expect(debt, isNotNull);
      await debt!.actualRetirement.timeout(const Duration(seconds: 20));
      await (debt.owner as FixedPdfNativeHandle).close();
    },
    timeout: const Timeout(Duration(seconds: 60)),
    skip: !Platform.isLinux || node == null,
  );
}
