// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../tool/check_thresholds.dart';

const _directory = 'lib/features/chat/presentation/controllers';
const _parent = '$_directory/chat_sender.dart';
const _audio = '$_directory/chat_sender_audio.dart';

void main() {
  test('Drive provider and its HTTP auth client fit the file ceiling', () {
    const directory = 'lib/services/backup/cloud_providers';
    for (final name in ['google_drive_provider', 'google_drive_auth_client']) {
      expect(
        countRealLines(File('$directory/$name.dart')),
        lessThanOrEqualTo(1500),
      );
    }
  });

  test('analytics transport and device context fit the file ceiling', () {
    for (final name in ['analytics_service', 'analytics_device_context']) {
      expect(
        countRealLines(File('lib/services/analytics/$name.dart')),
        lessThanOrEqualTo(1500),
      );
    }
  });

  test('ChatSender and its audio command each fit the file ceiling', () {
    expect(countRealLines(File(_parent)), lessThanOrEqualTo(1500));
    expect(File(_audio).existsSync(), isTrue);
    expect(countRealLines(File(_audio)), lessThanOrEqualTo(1500));
    expect(
      measureLargeFiles(
        Directory.current,
        dartFiles: [File(_parent), File(_audio)],
      ).count,
      0,
    );
  });

  test('measured large files fit the shared ratchet', () {
    final measured = measureLargeFiles(Directory.current);
    final baseline =
        jsonDecode(File('tool/thresholds_baseline.json').readAsStringSync())
            as Map<String, dynamic>;
    // Keep the measured count in red/green output without pinning future splits.
    stdout.writeln('Measured largeFileCount: ${measured.count}');
    expect(
      measured.count,
      lessThanOrEqualTo(baseline['largeFileCount']['baseline'] as int),
    );
    expect(measured.detail, isNot(contains(_parent)));
    expect(measured.detail, isNot(contains(_audio)));
  });
}
