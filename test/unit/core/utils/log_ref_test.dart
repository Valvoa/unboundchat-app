// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/utils/log_ref.dart';
import 'package:unboundchat/services/sync/sync_log.dart';

void main() {
  group('LogRef.uuid', () {
    test('is stable for the same input and differs for different inputs', () {
      const firstRaw = '123e4567-e89b-12d3-a456-426614174000';
      const secondRaw = '123e4567-e89b-12d3-a456-426614174001';

      final first = LogRef.uuid(firstRaw).token;

      expect(LogRef.uuid(firstRaw).token, first);
      expect(LogRef.uuid(secondRaw).token, isNot(first));
    });

    test('hashes valid UUID and ULID shapes to ten hex characters', () {
      final uuid = LogRef.uuid('{123e4567-e89b-12d3-a456-426614174000}').token;
      final ulid = LogRef.uuid('01ARZ3NDEKTSV4RRFFQ69G5FAV').token;

      expect(uuid, matches(RegExp(r'^[0-9a-f]{10}$')));
      expect(ulid, matches(RegExp(r'^[0-9a-f]{10}$')));
    });

    test('rejects low-entropy and non-identifier values without hashing', () {
      const rejected = [
        'private.person@example.com',
        '/home/private/person/file.txt',
        '47',
      ];

      for (final raw in rejected) {
        final token = LogRef.uuid(raw).token;

        expect(token, 'malformed');
        expect(token, isNot(contains(raw)));
      }
    });

    test('distinguishes absent and empty values', () {
      expect(LogRef.uuid(null).token, 'none');
      expect(LogRef.uuid('').token, 'empty');
    });
  });

  group('LogRef.syncRun', () {
    test('hashes a generated sync run token stably', () {
      final runId = SyncLog.newRunId();
      final first = LogRef.syncRun(runId).token;

      expect(runId, matches(RegExp(r'^[0-9a-z]{10,13}$')));
      expect(first, matches(RegExp(r'^[0-9a-f]{10}$')));
      expect(first, isNot('malformed'));
      expect(LogRef.syncRun(runId).token, first);
      expect(SyncLog.runRef(runId).token, first);
    });

    test('rejects invalid sync run token shapes', () {
      const rejected = ['HKZRZNT42Y', 'abc123', 'hkzrznt42!', ''];

      for (final raw in rejected) {
        expect(LogRef.syncRun(raw).token, 'malformed', reason: raw);
      }
    });
  });

  group('LogRef.agentMemory', () {
    test('hashes the reserved dotted profile identifier', () {
      final ref = LogRef.agentMemory('agent.profile.global').token;

      expect(ref, matches(RegExp(r'^[0-9a-f]{10}$')));
      expect(ref, isNot('malformed'));
    });
  });

  group('LogRef.agentRun', () {
    test('buckets legacy row ids and hashes UUID run ids', () {
      const uuid = '123e4567-e89b-12d3-a456-426614174000';

      expect(LogRef.agentRun('47').token, LogRef.rowId(47).token);
      expect(LogRef.agentRun('47').token, isNot('malformed'));
      expect(LogRef.agentRun(uuid).token, LogRef.uuid(uuid).token);
      expect(LogRef.agentRun(uuid).token, isNot('malformed'));
    });
  });

  group('LogRef.gateway', () {
    test('hashes every legacy and encrypted identifier shape compatibly', () {
      final ids = [
        '11111111-1111-4111-8111-111111111111',
        'abcdefab-cdef-abcd-efab-cdefabcdefab',
        '{11111111-1111-4111-8111-111111111111}',
        '123E4567-E89B-12D3-A456-426614174000',
        '01ARZ3NDEKTSV4RRFFQ69G5FAV',
        '11111111111111111111111111',
        'gw-byoc-123e4567-e89b-12d3-a456-426614174000',
        'gw-byoc-${'ab' * 16}',
        'gw-byoc-${'12' * 16}',
        'gw-a',
        'gw-_',
        'gw--',
        'gw-ALPHABETIC',
        'gw-agent.prod_1',
        'gw-${'a' * 80}',
        'gw-${'_' * 80}',
        'gw-${'a' * 117}',
      ];
      for (final id in ids) {
        final expected = sha256
            .convert(utf8.encode('unboundchat-log-ref:v1:$id'))
            .toString()
            .substring(0, 10);
        expect(LogRef.gateway(id).token, expected, reason: id);
        expect(LogRef.gateway(id).token, isNot(contains(id)));
      }
    });

    test('rejects invalid shapes and preserves absence markers', () {
      final invalid = [
        '47',
        '1234567890123456',
        'correcthorsebatterystaple',
        'private.person@example.com',
        '/home/private/person/file.txt',
        'https://example.com/private',
        'gw-',
        'gw-private content',
        'gw-private\n',
        'gw-a/b',
        'gw-a@b',
        'gw-a.',
        'gw-.a',
        'gw-${'a' * 118}',
        'gw-${'_' * 81}',
        '{11111111-1111-4111-8111-111111111111',
        47,
      ];
      for (final value in invalid) {
        expect(LogRef.gateway(value).token, 'malformed', reason: '$value');
      }
      expect(LogRef.gateway(null).token, 'none');
      expect(LogRef.gateway('').token, 'empty');
    });
  });

  group('LogRef.opaque', () {
    test('hashes valid opaque tokens and rejects invalid input', () {
      const token = 'A1b2C3d4E5f6G7h8';

      expect(LogRef.opaque(token).token, matches(RegExp(r'^[0-9a-f]{10}$')));
      expect(LogRef.opaque('too-short').token, 'malformed');
      expect(LogRef.opaque('invalid.email@example.com').token, 'malformed');
      expect(LogRef.opaque(null).token, 'none');
      expect(LogRef.opaque('').token, 'empty');
    });

    test('refuses to hash long single-character-class values', () {
      // A constant salt is only safe over high-entropy input. These are long
      // enough and inside the alphabet, so only the class check stops them
      // from being hashed into something a dictionary attack can reverse.
      const humanAuthored = 'correcthorsebatterystaple';
      const allDigits = '1234567890123456';

      expect(LogRef.opaque(humanAuthored).token, 'malformed');
      expect(LogRef.opaque(allDigits).token, 'malformed');

      // Machine-generated tokens carry both classes and still hash.
      expect(
        LogRef.opaque('deadbeefcafebabe0123').token,
        matches(RegExp(r'^[0-9a-f]{10}$')),
      );
      expect(
        LogRef.opaque('01ARZ3NDEKTSV4RRFFQ69G5FAV').token,
        matches(RegExp(r'^[0-9a-f]{10}$')),
      );
    });
  });

  group('LogRef.rowId', () {
    test('uses presence and coarse magnitude buckets at every boundary', () {
      expect(LogRef.rowId(null).token, 'unset');
      expect(LogRef.rowId(0).token, 'set');
      expect(LogRef.rowId(1).token, 'lt100');
      expect(LogRef.rowId(99).token, 'lt100');
      expect(LogRef.rowId(100).token, 'lt10k');
      expect(LogRef.rowId(9999).token, 'lt10k');
      expect(LogRef.rowId(10000).token, 'ge10k');
      expect(LogRef.rowId(-1).token, 'set');
    });
  });

  group('SyncLog.ref compatibility', () {
    test('keeps the historical salt, truncation, null, and empty behavior', () {
      const input = '123e4567-e89b-12d3-a456-426614174000';
      final expected = sha256
          .convert(utf8.encode('unboundchat-sync-log:$input'))
          .toString()
          .substring(0, 10);

      expect(SyncLog.ref(input), expected);
      expect(SyncLog.ref(null), 'none');
      expect(SyncLog.ref(''), 'empty');
    });
  });
}
