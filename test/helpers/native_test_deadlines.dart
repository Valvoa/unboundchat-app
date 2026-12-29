// SPDX-License-Identifier: MIT
// Harness deadlines for tests that drive real native processes.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/agent_code_sandbox.dart';

/// Whether this test isolate runs with the VM service on.
///
/// `flutter test` enables the VM service exactly for `--coverage`,
/// `--start-paused` and `--enable-vmservice`, and otherwise starts
/// flutter_tester with `--disable-vm-service` (flutter_tools
/// `commands/test.dart`: `enableVmService: collector != null || startPaused ||
/// enableVmService`).
bool get nativeTestInstrumented =>
    !Platform.executableArguments.contains('--disable-vm-service');

/// Multiplier for harness allowances on instrumented runs. It never applies to
/// product deadlines.
///
/// Measured on the gate host (16 vCPUs), 2026-10-11:
/// - Dart-heavy fixture work, plain vs `--coverage`, was 1.07-1.17x
///   (28.3 vs 30.2 s for local-source admission).
/// - Per-test durations across `test/unit/services/agent/code/` were
///   median 0.92x and p90 1.19x (118 tests of at least 200 ms).
/// The nightly runs four coverage shards. Each shard's flutter_tools process
/// also parses roughly 20 s of coverage JSON synchronously per finished file,
/// which adds about one busy core per shard. 2x covers both with margin. These
/// allowances guard against hangs, not latency.
const nativeCoverageFactor = 2;

/// [plain], scaled by [nativeCoverageFactor] when the run is instrumented.
Duration nativeHarnessAllowance(Duration plain, {bool? instrumented}) =>
    (instrumented ?? nativeTestInstrumented)
    ? plain * nativeCoverageFactor
    : plain;

/// A test timeout that can only expire after the product's own deadlines.
///
/// [product] is the sum of the deadlines the product enforces on the work the
/// test waits for. It is fixed product behaviour and is never scaled. Only
/// [harness] (test setup, fixture validation and joins) grows on instrumented
/// runs.
Timeout nativeHarnessTimeout({
  required Duration product,
  required Duration harness,
  bool? instrumented,
}) => Timeout(
  product + nativeHarnessAllowance(harness, instrumented: instrumented),
);

/// Guardian launch proof: `code_process_owner.mjs` polls systemd for the unit
/// for at most 30 s before it reports `ready`.
const codeOwnerLaunchProof = Duration(seconds: 30);

/// `CodeSandboxProcessOwner.close` bounds observable retirement at 15 s.
const codeOwnerRetirement = Duration(seconds: 15);

/// Product deadlines of one Linux code-sandbox run: launch proof, the cell's
/// own work deadline, then bounded retirement.
Duration codeSandboxRunEnvelope({int? workMs}) =>
    codeOwnerLaunchProof +
    Duration(milliseconds: workMs ?? CodeRunRequest(code: ' ').timeoutMs) +
    codeOwnerRetirement;

/// The native join did not settle within its bound. Whether the native work
/// retired is unknown.
final class NativeJoinTimeout implements Exception {
  const NativeJoinTimeout(this.what, this.within);
  final String what;
  final Duration within;
  @override
  String toString() =>
      'Native join "$what" did not settle within ${within.inSeconds} s; '
      'its retirement is unknown.';
}

/// Joins native work from a tear-down, with a bound.
///
/// package:test stops re-arming a test's timeout once the test has completed.
/// A tear-down that runs after a timeout therefore has no deadline, and an
/// unbounded join there would hang the file and its shard. On expiry this
/// throws [NativeJoinTimeout], which fails the test with the joined work named.
Future<T> joinNativeWork<T>(
  Future<T> work, {
  required Duration within,
  required String what,
}) => work.timeout(
  within,
  onTimeout: () => throw NativeJoinTimeout(what, within),
);
