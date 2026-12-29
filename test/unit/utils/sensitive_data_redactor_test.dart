// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/sensitive_data_redactor.dart';

void main() {
  group('SensitiveDataRedactor', () {
    test('drops SQL bound parameters but keeps the failing statement', () {
      // Exactly what `SqliteException.toString()` produces: the statement uses
      // `?` placeholders, and the row's real values follow it.
      const input =
          'SqliteException(2067): UNIQUE constraint failed: '
          'conversations.sync_id\n'
          '  Causing statement: INSERT INTO conversations (title, sync_id) '
          'VALUES (?, ?), parameters: My private therapy notes, abc-123';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, isNot(contains('My private therapy notes')));
      expect(redacted, contains('parameters: [REDACTED]'));
      // The diagnosable half survives: result code, constraint and columns.
      expect(redacted, contains('UNIQUE constraint failed'));
      expect(redacted, contains('INSERT INTO conversations'));
    });

    test('redacts bound values that themselves contain newlines', () {
      // Message bodies are multiline; a single-line bound would leak every
      // line after the first into the durable log.
      const input =
          'SqliteException(787): FOREIGN KEY constraint failed\n'
          '  Causing statement: INSERT INTO messages (content) VALUES (?), '
          'parameters: first line of a private message\n'
          'second line with an email marko@example.com\n'
          'third line, still the bound value';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, isNot(contains('first line of a private message')));
      expect(redacted, isNot(contains('second line')));
      expect(redacted, isNot(contains('third line')));
      expect(redacted, contains('parameters: [REDACTED]'));
      expect(redacted, contains('FOREIGN KEY constraint failed'));
    });

    test('bound content that mimics a stack frame does not end redaction', () {
      // A message body whose line starts with "#0 " looked like a frame to a
      // loose boundary, so everything after it survived into the log.
      const input =
          'SqliteException(19): NOT NULL constraint failed, '
          'parameters: notes\n'
          '#0 private therapy detail\n'
          '#1 more private content';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, isNot(contains('private therapy detail')));
      expect(redacted, isNot(contains('more private content')));
      expect(redacted, contains('parameters: [REDACTED]'));
    });

    test('stack-shaped SQL content is redacted through the end', () {
      const prefix =
          'SqliteException(787): FOREIGN KEY constraint failed\n'
          '  Causing statement: INSERT INTO messages (content) VALUES (?)';
      const input =
          '$prefix, parameters: private sentinel\n'
          '#0 private sentinel (still message)\n'
          'more private sentinel';
      const expected = '$prefix, parameters: [REDACTED]';
      expect(SensitiveDataRedactor.redact(input), expected);
      expect(SensitiveDataRedactor.redactGeneric(input), expected);
      expect(
        SensitiveDataRedactor.redactBounded(input, maxChars: 1024),
        expected,
      );
      const stack =
          '#0 SyncService.pull (package:unboundchat/services/sync.dart:42)';
      expect(SensitiveDataRedactor.redact(stack), stack);
    });

    test('redacts OpenAI and OpenRouter style API keys', () {
      const input =
          'keys sk-abcdefghijklmnopqrstuvwxyz and '
          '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';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, isNot(contains('abcdefghijklmnopqrstuvwxyz')));
      expect(redacted, isNot(contains('sk-or-v1-0e6f44')));
      expect(redacted, contains('sk-[REDACTED]'));
    });

    test('redacts Google API keys', () {
      const input = 'google key AIzaSyA1234567890abcdefghijklmnopqrstuvwxyz';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, contains('AIza[REDACTED]'));
      expect(redacted, isNot(contains('AIzaSyA1234567890')));
    });

    test('redacts bearer tokens, JWTs, and emails', () {
      const input =
          'Bearer abc.def-123_456 email user@example.com jwt '
          'eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYW5vbiJ9.c2lnbmF0dXJl';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, contains('Bearer [REDACTED]'));
      expect(redacted, contains('[EMAIL_REDACTED]'));
      expect(redacted, contains('[JWT_REDACTED]'));
      expect(redacted, isNot(contains('user@example.com')));
      expect(redacted, isNot(contains('abc.def-123_456')));
      expect(redacted, isNot(contains('c2lnbmF0dXJl')));
    });

    test('redacts sensitive query parameter values', () {
      const input =
          'https://example.test/v1/models?api_key=secret-key'
          '&next=public&refresh_token=secret-token&authCode=secret-auth'
          '&client_secret=secret-client';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, contains('api_key=[REDACTED]'));
      expect(redacted, contains('refresh_token=[REDACTED]'));
      expect(redacted, contains('authCode=[REDACTED]'));
      expect(redacted, contains('client_secret=[REDACTED]'));
      expect(redacted, contains('next=public'));
      expect(redacted, isNot(contains('secret-key')));
      expect(redacted, isNot(contains('secret-token')));
      expect(redacted, isNot(contains('secret-auth')));
      expect(redacted, isNot(contains('secret-client')));
    });

    test('redacts local user paths across desktop platforms', () {
      const input =
          r'windows C:\Users\example\AppData\Local\chatapp\db.sqlite '
          r'win2 C:/Users/alex/Documents/log.txt '
          'mac /Users/jordan/Library/Application Support/app.log '
          'linux /home/sam/.config/app/log.txt';

      final redacted = SensitiveDataRedactor.redact(input);

      expect(redacted, contains(r'C:\Users\[USER_REDACTED]\AppData'));
      expect(redacted, contains('C:/Users/[USER_REDACTED]/Documents'));
      expect(redacted, contains('/Users/[USER_REDACTED]/Library'));
      expect(redacted, contains('/home/[USER_REDACTED]/.config'));
      expect(redacted, isNot(contains('marko')));
      expect(redacted, isNot(contains('alex')));
      expect(redacted, isNot(contains('jordan')));
      expect(redacted, isNot(contains('sam')));
    });

    test('redacts UUIDs used by sync identifiers', () {
      const uuid = '123e4567-e89b-12d3-a456-426614174000';
      const input = 'sync_id=$uuid';

      expect(SensitiveDataRedactor.redact(input), 'sync_id=[UUID_REDACTED]');
      expect(SensitiveDataRedactor.redactGeneric(input), 'sync_id=[REDACTED]');
    });

    test('redacts structured values recursively', () {
      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJyb2xlIjoiYW5vbiJ9.c2lnbmF0dXJl';
      final input = {
        'url': 'https://example.test/callback?token=$jwt&ok=true',
        'nested': [
          {'email': 'person@example.com'},
          {'authorization': 'Bearer should-not-survive'},
          r'C:\Users\example\Desktop\debug.txt',
        ],
        'count': 3,
      };

      final redacted = SensitiveDataRedactor.redactValue(input) as Map;

      expect(redacted['url'], contains('token=[REDACTED]'));
      expect(redacted['url'], contains('ok=true'));
      expect(redacted['nested'][0]['email'], '[EMAIL_REDACTED]');
      expect(redacted['nested'][1]['authorization'], '[REDACTED]');
      expect(redacted['nested'][2], contains('[USER_REDACTED]'));
      expect(redacted['count'], 3);
      expect(redacted.toString(), isNot(contains('person@example.com')));
      expect(redacted.toString(), isNot(contains('should-not-survive')));
      expect(redacted.toString(), isNot(contains('marko')));
    });

    test('generic redaction collapses matches to a shared marker', () {
      const input =
          'email user@example.com key sk-abcdefghijklmnopqrstuvwxyz '
          'google AIzaSyA1234567890abcdefghijklmnopqrstuvwxyz';

      final redacted = SensitiveDataRedactor.redactGeneric(input);

      expect(redacted, contains('[REDACTED]'));
      expect(redacted, isNot(contains('[EMAIL_REDACTED]')));
      expect(redacted, isNot(contains('user@example.com')));
      expect(redacted, isNot(contains('abcdefghijklmnopqrstuvwxyz')));
    });
  });
}
