// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';

import '../../helpers/native_test_deadlines.dart';

void main() {
  test('harness allowances scale only on instrumented runs', () {
    const harness = Duration(seconds: 15);
    expect(nativeHarnessAllowance(harness, instrumented: false), harness);
    expect(
      nativeHarnessAllowance(harness, instrumented: true),
      harness * nativeCoverageFactor,
    );
    final product = codeSandboxRunEnvelope();
    for (final instrumented in [false, true]) {
      final timeout = nativeHarnessTimeout(
        product: product,
        harness: harness,
        instrumented: instrumented,
      );
      expect(
        timeout.duration! - product,
        nativeHarnessAllowance(harness, instrumented: instrumented),
        reason: 'product deadlines never scale',
      );
    }
  });

  test('flutter_tester states its VM service mode explicitly', () {
    final arguments = Platform.executableArguments;
    // Detection relies on flutter_tools passing exactly one of these.
    expect(
      arguments.contains('--disable-vm-service') ^
          arguments.any((a) => a.startsWith('--vm-service-port=')),
      isTrue,
      reason: arguments.join(' '),
    );
    expect(
      nativeTestInstrumented,
      arguments.any((a) => a.startsWith('--vm-service-port=')),
    );
  });

  test('mirrored product deadlines match their sources', () {
    final guardian = File(
      'linux/browser/code_process_owner.mjs',
    ).readAsStringSync();
    expect(
      guardian,
      contains(
        'const until = performance.now() + '
        '${codeOwnerLaunchProof.inMilliseconds};',
      ),
    );
    expect(
      codeSandboxRunEnvelope(),
      codeOwnerLaunchProof +
          Duration(milliseconds: CodeRunRequest(code: ' ').timeoutMs) +
          codeOwnerRetirement,
    );
  });

  test(
    'a native join that never settles fails within its bound',
    () async {
      final watch = Stopwatch()..start();
      await expectLater(
        joinNativeWork(
          Completer<void>().future,
          within: const Duration(milliseconds: 200),
          what: 'never settles',
        ),
        throwsA(
          isA<NativeJoinTimeout>().having(
            (e) => e.what,
            'what',
            'never settles',
          ),
        ),
      );
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  test('a settled native join returns its result', () async {
    expect(
      await joinNativeWork(
        Future.value(7),
        within: const Duration(seconds: 1),
        what: 'settled',
      ),
      7,
    );
  });
}
