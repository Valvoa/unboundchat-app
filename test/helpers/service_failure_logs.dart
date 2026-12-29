// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

List<String> captureServiceFailureLogs() {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return lines;
}

void expectServiceFailureLog(
  List<String> lines, {
  required String event,
  required String source,
}) {
  final matches = lines.where(
    (line) =>
        line.contains('event=$event ') && line.contains('origin=$source '),
  );
  expect(matches, isNotEmpty, reason: lines.join('\n'));
  for (final line in matches) {
    expect(line, contains('failureCategory='));
    expect(line, contains('errorCode='));
    expect(line, contains('name='));
    expect(line, isNot(contains('private-failure-content')));
  }
}
