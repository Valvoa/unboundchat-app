// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/log_settings_screen.dart';

void main() {
  test(
    'log preview reads the level token and removes the duplicate prefix',
    () {
      expect(parseLogPreviewLine('[2026-09-28] INFO request mentions ERROR'), (
        level: 'INFO',
        message: 'request mentions ERROR',
      ));
      expect(parseLogPreviewLine('[2026-09-28] WARN retry'), (
        level: 'WARN',
        message: 'retry',
      ));
      expect(parseLogPreviewLine('[2026-09-28] ERROR failed'), (
        level: 'ERROR',
        message: 'failed',
      ));
    },
  );
}
