// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

/// Captures exported records, including the privacy boundary at the call site.
class SilentErrorLogCapture {
  final lines = <String>[];

  void Function(String)? observe;

  void install() => AppLogger.instance.installSessionSink((line) {
    lines.add(line);
    observe?.call(line);
  });
  void clear() => AppLogger.instance.clearSessionSink();

  void expectFailure({
    required String event,
    required String source,
    String code = 'async_read_failed',
    String? type,
  }) {
    expect(
      lines,
      contains(
        allOf(
          contains('event=$event'),
          contains('entityKind=$source'),
          contains('errorCode=$code'),
          type == null
              ? contains('errorRuntimeType=')
              : contains('errorRuntimeType=$type'),
        ),
      ),
    );
    expect(lines.join('\n'), isNot(contains('private-canary')));
  }
}
