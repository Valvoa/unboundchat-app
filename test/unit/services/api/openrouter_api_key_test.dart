// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_errors.dart';
import 'package:unboundchat/services/api/openrouter_api_key.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';

void main() {
  const key = 'synthetic-key-material-never-log';
  late List<String> logs;

  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });

  tearDown(() => AppLogger.instance.clearSessionSink());

  final invalidKey = isA<OpenRouterException>()
      .having((error) => error.message, 'message', 'Invalid API key')
      .having((error) => error.code, 'code', 'auth_error')
      .having(
        (error) => error.errorCode,
        'errorCode',
        AppErrorCode.providerAuthenticationFailed,
      );

  test('cleans pasted credentials before exposing the header value', () {
    final credential = loadOpenRouterApiKey('\uFEFF$key\r\n\u200B');

    expect(credential.headerValue, key);
    expect(credential.requireValid, returnsNormally);
    expect(logs, isEmpty);
  });

  for (final storedCredential in [false, true]) {
    test('rejects an inner illegal character '
        '(stored credential: $storedCredential)', () {
      const rejected = '$key\u200B-material';
      if (storedCredential) {
        final credential = loadOpenRouterApiKey(
          rejected,
          storedCredential: true,
        );
        expect(credential.headerValue, isEmpty);
        expect(credential.requireValid, throwsA(invalidKey));
        expect(credential.requireValid, throwsA(invalidKey));
      } else {
        expect(() => loadOpenRouterApiKey(rejected), throwsA(invalidKey));
      }

      final rows = logs.where(
        (line) => line.contains('event=${LogEvents.apiProviderFailed.id} '),
      );
      expect(rows, hasLength(1));
      expect(rows.single, contains('provider=openrouter'));
      expect(rows.single, contains('reason=key_invalid_characters'));
      expect(rows.single, contains('errorCode=provider_authentication_failed'));
      expect(logs.join('\n'), isNot(contains(key)));
      expect(logs.join('\n'), isNot(contains('\u200B')));
    });
  }
}
