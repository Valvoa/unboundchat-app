// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/crash_probe_config.dart';

void main() {
  test('crash probe is disabled without the compile-time define', () {
    expect(CrashProbeConfig.isEnabled, isFalse);
  });

  test('coded exception retains its source-literal marker', () {
    expect(
      const CrashProbeCodedException().toString(),
      contains('crash_probe.coded.triggered'),
    );
  });
}
