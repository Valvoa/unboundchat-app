// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/sync/sync_log.dart';

void main() {
  group('SyncLog', () {
    test('hashes references without exposing raw identifiers', () {
      const raw = '123e4567-e89b-12d3-a456-426614174000';

      final first = SyncLog.ref(raw);
      final second = SyncLog.ref(raw);
      final other = SyncLog.ref('123e4567-e89b-12d3-a456-426614174001');

      expect(first, second);
      expect(first, isNot(other));
      expect(first, isNot(contains(raw)));
      expect(SyncLog.syncRef(raw), 'syncRef=$first');
    });

    test('formats run-scoped messages', () {
      expect(
        SyncLog.message('run-1', 'pull started'),
        'Sync[run-1]: pull started',
      );
      expect(SyncLog.message(null, 'pull started'), 'Sync: pull started');
    });

    test('summarizes errors without leaking free-form details', () {
      final summary = SyncLog.errorSummary(
        Exception(r'C:\Users\example\Documents\secret.txt status=42501'),
      );

      expect(summary, contains('type='));
      expect(summary, contains('pg=42501'));
      expect(summary, isNot(contains('secret.txt')));
      expect(summary, isNot(contains('marko')));
    });

    test('separates a local constraint failure from a server schema one', () {
      // The 1.5.71 investigation stalled because both collapsed to
      // `category=schema`, which reads as a server contract mismatch.
      final local = SyncLog.errorSummary(
        Exception(
          'SqliteException(2067): UNIQUE constraint failed: '
          'conversations.sync_id',
        ),
      );
      expect(local, contains('category=constraint'));
      expect(local, contains('sqlite=2067'));

      final missingColumn = SyncLog.errorSummary(
        Exception('SqliteException(1): no such column: agent_settings'),
      );
      expect(missingColumn, contains('category=missing_column'));

      final serverSchema = SyncLog.errorSummary(
        Exception('column "change_seq" does not exist'),
      );
      expect(serverSchema, contains('category=schema'));
    });

    test('decrypt and network classification still win over constraint', () {
      expect(
        SyncLog.errorSummary(Exception('SecretBoxAuthenticationError')),
        contains('category=decrypt'),
      );
      expect(
        SyncLog.errorSummary(
          Exception('SocketException: constraint-like text'),
        ),
        contains('category=network'),
      );
    });

    test('unwrapCause returns the error itself when nothing wraps it', () {
      final error = Exception('plain');

      expect(identical(SyncLog.unwrapCause(error), error), isTrue);
      expect(SyncLog.errorSummary(error), isNot(contains('wrapped=')));
    });

    test('never promotes OAuth query parameters into error summaries', () {
      const authCode = 'private-oauth-code';
      const state = 'private-state';
      final summary = SyncLog.errorSummary(
        Exception(
          'GET /callback?code=$authCode&state=$state failed status=401',
        ),
      );

      expect(summary, contains('http=401'));
      expect(summary, isNot(contains(authCode)));
      expect(summary, isNot(contains(state)));
    });
  });
}
