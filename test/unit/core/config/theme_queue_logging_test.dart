// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme_preference_format.dart';

import '../../../helpers/silent_error_log_capture.dart';

void main() {
  test(
    'failed theme work logs, propagates, and leaves the queue usable',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final failure = StateError('private-canary');
      await expectLater(
        ThemePreferenceFormat.serialize<void>(() async => throw failure),
        throwsA(same(failure)),
      );
      expect(await ThemePreferenceFormat.serialize(() async => 42), 42);
      logs.expectFailure(
        event: 'ui.async_dependency.degraded',
        source: 'theme_preference_queue',
        type: 'StateError',
      );
    },
  );
}
