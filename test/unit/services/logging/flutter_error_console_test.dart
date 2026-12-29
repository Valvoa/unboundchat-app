// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/flutter_error_console.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<FlutterErrorDetails> presented;

  setUp(() {
    final onError = FlutterError.onError;
    final presentError = FlutterError.presentError;
    final platformError = PlatformDispatcher.instance.onError;
    addTearDown(() {
      FlutterError.onError = onError;
      FlutterError.presentError = presentError;
      PlatformDispatcher.instance.onError = platformError;
    });
    presented = <FlutterErrorDetails>[];
    FlutterError.presentError = presented.add;
    ensureBindingWithConsoleSafeFlutterErrors();
  });

  test('a startup framework error reaches the console without its input', () {
    final stack = StackTrace.fromString(
      '#0 parse (package:example/parse.dart:3:1)',
    );
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: const FormatException(
          'sentinel-message',
          'sentinel-source',
          3,
        ),
        stack: stack,
        library: 'startup fixture',
      ),
    );

    final details = presented.single;
    final exception = details.exception as FormatException;
    expect(exception.message, 'content withheld');
    expect(exception.source, isNull);
    expect(exception.offset, 3);
    expect(details.stack, same(stack));
    expect(details.library, 'startup fixture');
    expect(details.toString(), isNot(contains('sentinel')));
  });

  test('other startup framework errors reach the console unchanged', () {
    final details = FlutterErrorDetails(
      exception: StateError('startup fixture'),
    );
    FlutterError.reportError(details);

    expect(presented.single, same(details));
  });

  test('a root-zone error before the launch handler is recorded by type', () {
    final lines = captureServiceFailureLogs();

    final handled = PlatformDispatcher.instance.onError!(
      StateError('sentinel-message'),
      StackTrace.fromString(
        '#0 sentinelFrame (package:example/early.dart:1:1)',
      ),
    );

    expect(handled, isTrue);
    final records = lines
        .where((line) => line.contains('event=ui.platform_error.failed'))
        .toList();
    expect(records, hasLength(1), reason: lines.join('\n'));
    expect(records.single, contains('errorType=StateError'));
    expect(lines.join('\n'), isNot(contains('sentinel')));
  });
}
