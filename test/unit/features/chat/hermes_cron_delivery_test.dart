// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/hermes_cron_delivery.dart';

void main() {
  final cases =
      jsonDecode(
            File(
              'test/fixtures/hermes_cron_delivery_cases.json',
            ).readAsStringSync(),
          )
          as List<dynamic>;
  for (final entry in cases.cast<Map<String, dynamic>>()) {
    test(entry['name'] as String, () {
      final result = parseHermesCronDelivery(entry['content'] as String);
      expect(
        result == null
            ? null
            : {
                'jobName': result.jobName,
                'jobId': result.jobId,
                'body': result.body,
                'bodyStart': result.bodyStart,
              },
        entry['expected'],
      );
    });
  }
  test('200000 characters and hostile near-matches stay fast', () {
    final body = 'x' * 200000;
    final watch = Stopwatch()..start();
    expect(
      parseHermesCronDelivery(
        'Cronjob Response: Daily\n(job_id: abc)\n-------------\n\n$body',
      )?.body,
      body,
    );
    expect(parseHermesCronDelivery('Cronjob Response: $body'), isNull);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });
}
