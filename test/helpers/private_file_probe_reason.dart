// SPDX-License-Identifier: MIT
import 'dart:io';

/// Failure text for a lock-probe exit-code check: the probe's last output.
///
/// Pass it as `reason:` so a wrong exit code shows why the probe failed.
String probeReason(ProcessResult probe) {
  String tail(Object? out) {
    final text = '$out';
    return text.length <= 2000 ? text : text.substring(text.length - 2000);
  }

  return 'lock probe exit ${probe.exitCode}\n'
      'stderr: ${tail(probe.stderr)}\n'
      'stdout: ${tail(probe.stdout)}';
}
