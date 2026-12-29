// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/message_portability.dart';

void main() {
  group('portable message metadata', () {
    test(
      'preserves absent, malformed, non-object and ordinary text exactly',
      () {
        for (final encoded in <String?>[
          null,
          '',
          '  ',
          '{broken',
          '{"hermesTransferBinding":1,}',
          '[{"hermesTransferBinding":1}]',
          '"hermesTransferBinding"',
          'null',
          '  { "ordinary" : null, "nested": {"hermesTransferBinding":1} } \n',
        ]) {
          expect(portableMessageRequestMetadata(encoded), encoded);
        }
      },
    );

    test(
      'removes duplicate and escaped authority keys, retaining unknown tokens',
      () {
        const original = r''' {
        "hermesTransferBinding":{"grant":"expired"},
        "duplicate":1,"duplicate":2,
        "exactNumber":123456789012345678901234567890.123456789,
        "nested":{"hermesTransferBinding":{"keep":true}},
        "quoted":"comma, braces{} brackets[] escaped\" quote\\",
        "nullable":null,
        "\u0068ermesTransferBinding":{"grant":"also expired"},
        "hermesTransferBinding":null
      } ''';
        final portable = portableMessageRequestMetadata(original);
        expect(portable, isNotNull);
        expect(portable, contains('"duplicate":1,"duplicate":2'));
        expect(portable, contains('123456789012345678901234567890.123456789'));
        expect(
          portable,
          contains('"nested":{"hermesTransferBinding":{"keep":true}}'),
        );
        expect(
          portable,
          contains(r'"quoted":"comma, braces{} brackets[] escaped\" quote\\"'),
        );
        expect(portable, contains('"nullable":null'));
        expect(portable, isNot(contains('expired')));
        expect(portableMessageRequestMetadata(portable), portable);
        expect(
          portableMessageRequestMetadata('{"hermesTransferBinding":null}'),
          '{}',
        );
      },
    );
  });

  group('detached NativeDatabase candidates', () {
    late Directory root;
    late File file;
    setUp(() async {
      root = await Directory.systemTemp.createTemp('message-portability-');
      file = File('${root.path}/candidate.sqlite');
    });
    tearDown(() async => root.delete(recursive: true));

    test(
      'scrubs multiple bounded pages without changing history or SQLite types',
      () async {
        await AppDatabase.editBackupSnapshot(file, (candidate) async {
          await candidate.customStatement(
            'CREATE TABLE messages '
            '(id INTEGER PRIMARY KEY, request_metadata, content TEXT, sync_id TEXT, status TEXT)',
          );
          const bound =
              '{"hermesTransferBinding":{"grant":"original"},"keep":null}';
          final ids = <int>[
            -9223372036854775807,
            -1,
            ...List.generate(389, (i) => i * 3),
            9223372036854775807,
          ];
          await candidate.transaction(() async {
            for (final id in ids) {
              await candidate.customStatement(
                'INSERT INTO messages VALUES (?, ?, ?, ?, ?)',
                [id, bound, 'history-$id', 'sync-$id', 'queued'],
              );
            }
            await candidate.customStatement(
              'INSERT INTO messages VALUES (2,NULL,\'null\',NULL,\'sent\')',
            );
            await candidate.customStatement(
              'INSERT INTO messages VALUES (4,x\'0102\',\'blob\',NULL,\'sent\')',
            );
            await candidate.customStatement(
              'INSERT INTO messages VALUES (5,?,\'malformed\',NULL,\'sent\')',
              ['{"hermesTransferBinding":'],
            );
            await stripDeviceLocalMessageAuthority(candidate);
          });
          final rows = await candidate
              .customSelect('SELECT * FROM messages ORDER BY id')
              .get();
          expect(rows, hasLength(ids.length + 3));
          for (final row in rows.where(
            (row) => ids.contains(row.read<int>('id')),
          )) {
            final id = row.read<int>('id');
            expect(row.data['request_metadata'], '{"keep":null}');
            expect(row.data['content'], 'history-$id');
            expect(row.data['sync_id'], 'sync-$id');
            expect(row.data['status'], 'queued');
          }
          final types = await candidate
              .customSelect(
                'SELECT id,typeof(request_metadata) AS type FROM messages WHERE id IN (2,4)',
              )
              .get();
          expect(types.map((row) => row.data['type']), ['null', 'blob']);
          expect(
            rows
                .singleWhere((row) => row.read<int>('id') == 5)
                .data['request_metadata'],
            '{"hermesTransferBinding":',
          );
        });
      },
    );

    test(
      'cancellation rolls back earlier scrubbed rows in the candidate transaction',
      () async {
        await AppDatabase.editBackupSnapshot(file, (candidate) async {
          await candidate.customStatement(
            'CREATE TABLE messages (id INTEGER PRIMARY KEY, request_metadata TEXT)',
          );
          const original = '{"hermesTransferBinding":{"grant":"old"},"keep":1}';
          for (var id = 0; id < 300; id++) {
            await candidate.customStatement(
              'INSERT INTO messages VALUES (?,?)',
              [id, original],
            );
          }
          var observations = 0;
          await expectLater(
            candidate.transaction(
              () => stripDeviceLocalMessageAuthority(
                candidate,
                requireCurrent: () {
                  if (++observations > 200) {
                    throw StateError('candidate ownership retired');
                  }
                },
              ),
            ),
            throwsStateError,
          );
          final unchanged = await candidate
              .customSelect(
                'SELECT COUNT(*) AS count FROM messages WHERE request_metadata = ?',
                variables: const [Variable<String>(original)],
              )
              .getSingle();
          expect(unchanged.read<int>('count'), 300);
        });
      },
    );

    test(
      'portable receipt authority is cleared across pages without changing debt; local copies retain it',
      () async {
        await AppDatabase.editBackupSnapshot(file, (candidate) async {
          // Receipt scrubbing also works when an old candidate has no message metadata.
          await candidate.customStatement(
            'CREATE TABLE messages (id INTEGER PRIMARY KEY, content TEXT)',
          );
          await candidate.customStatement(
            'CREATE TABLE hermes_message_media '
            '(id INTEGER PRIMARY KEY, original_transfer_authority, event_id TEXT, transfer_fence INTEGER)',
          );
          for (var id = -5; id < 300; id++) {
            await candidate.customStatement(
              'INSERT INTO hermes_message_media VALUES (?,?,?,?)',
              [
                id,
                id.isEven
                    ? '{"hermesTransferBinding":{"grant":"old"}}'
                    : '{malformed',
                'event-$id',
                id + 10,
              ],
            );
          }
          final localRecovery = File('${root.path}/recovery.sqlite');
          await candidate.customStatement('VACUUM INTO ?', [
            localRecovery.path,
          ]);
          await candidate.transaction(
            () => stripDeviceLocalMessageAuthority(candidate),
          );
          final rows = await candidate
              .customSelect('SELECT * FROM hermes_message_media ORDER BY id')
              .get();
          expect(rows, hasLength(305));
          for (final row in rows) {
            final id = row.read<int>('id');
            expect(row.data['original_transfer_authority'], isNull);
            expect(row.data['event_id'], 'event-$id');
            expect(row.data['transfer_fence'], id + 10);
          }
          await AppDatabase.editBackupSnapshot(localRecovery, (recovery) async {
            final retained = await recovery
                .customSelect(
                  'SELECT COUNT(*) AS count FROM hermes_message_media WHERE original_transfer_authority IS NOT NULL',
                )
                .getSingle();
            expect(retained.read<int>('count'), 305);
          });
        });
      },
    );

    test('old schemas without metadata are unchanged', () async {
      await AppDatabase.editBackupSnapshot(file, (candidate) async {
        await candidate.customStatement(
          'CREATE TABLE messages (id INTEGER PRIMARY KEY, content TEXT)',
        );
        await candidate.customStatement(
          'INSERT INTO messages VALUES (7,\'old history\')',
        );
        await candidate.transaction(
          () => stripDeviceLocalMessageAuthority(candidate),
        );
        final row = await candidate
            .customSelect('SELECT * FROM messages')
            .getSingle();
        expect(row.data, {'id': 7, 'content': 'old history'});
      });
    });
  });
}
