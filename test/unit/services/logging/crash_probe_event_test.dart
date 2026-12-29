// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  test('crash probe event has the ruled id and info level', () {
    expect(
      LogEvents.analyticsCrashProbeObserved.id,
      'analytics.crash_probe.observed',
    );
    expect(LogEvents.analyticsCrashProbeObserved.level, LogLevel.info);
  });
}
